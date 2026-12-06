import Foundation
import MultipeerConnectivity
import UIKit

struct P2PFileDescriptor: Codable, Equatable, Sendable {
    let relativePath: String
    let bytes: Int64
}

struct P2PIncomingOffer: Identifiable, Equatable {
    let id: String
    let peer: MCPeerID
    let bookId: String
    let bookTitle: String
    let bookAuthor: String
    let chapterCount: Int
    let totalBytes: Int64
    let files: [P2PFileDescriptor]
}

struct P2PTransferState: Equatable {
    enum Direction {
        case sending
        case receiving
    }

    let id: String
    let direction: Direction
    let peerName: String
    let bookTitle: String
}

private enum P2PControlMessage: Codable {
    case offer(
        transferId: String,
        bookId: String,
        bookTitle: String,
        bookAuthor: String,
        chapterCount: Int,
        totalBytes: Int64,
        files: [P2PFileDescriptor]
    )
    case accept(transferId: String, skipRelativePaths: [String])
    case reject(transferId: String)
    case cancel(transferId: String)
    case completed(transferId: String)
}

@MainActor
final class P2PTransferProgress: ObservableObject {
    @Published var completedBytes: Int64 = 0
    @Published var totalBytes: Int64 = 1
    @Published var completedFiles: Int = 0
    @Published var totalFiles: Int = 0
    @Published var currentFileName: String = ""
    @Published var speedBytesPerSec: Double = 0

    var fraction: Double {
        guard totalBytes > 0 else { return totalFiles > 0 ? Double(completedFiles) / Double(totalFiles) : 0 }
        return min(1.0, max(0.0, Double(completedBytes) / Double(totalBytes)))
    }

    func reset(totalBytes: Int64 = 1, totalFiles: Int = 0, currentFileName: String = "") {
        self.completedBytes = 0
        self.totalBytes = max(1, totalBytes)
        self.completedFiles = 0
        self.totalFiles = totalFiles
        self.currentFileName = currentFileName
        self.speedBytesPerSec = 0
    }
}

private final class KVOProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastUptime: TimeInterval = 0

    func shouldEmit(fractionCompleted: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        if fractionCompleted >= 1.0 || now - lastUptime >= 0.15 {
            lastUptime = now
            return true
        }
        return false
    }
}

@MainActor
final class P2PTransferService: NSObject, ObservableObject {
    static let serviceType = "yuting-p2p"

    @Published private(set) var isActive = false
    @Published private(set) var discoveredPeers: [MCPeerID] = []
    @Published private(set) var connectedPeers: [MCPeerID] = []
    @Published var incomingOffer: P2PIncomingOffer?
    @Published private(set) var activeTransfer: P2PTransferState?
    @Published var statusMessage: String?
    @Published var errorMessage: String?

    let transferProgress = P2PTransferProgress()
    let localPeerID: MCPeerID

    private var session: MCSession?
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?

    private weak var library: BookLibraryStore?
    private weak var player: AudioPlayerManager?

    private var pendingOutbound: (
        transferId: String,
        peer: MCPeerID,
        book: BookManifest,
        entries: [(relativePath: String, url: URL, bytes: Int64)]
    )?

    private struct ReceivingMeta {
        let offer: P2PIncomingOffer
        let stagingDir: URL
        let fileSizeByPath: [String: Int64]
        let expectedBytes: Int64
        var finishedFileBytes: Int64
        var gate: P2PReceiveCompletionGate
    }

    private var activeReceivingMeta: ReceivingMeta?
    private var activePeerID: MCPeerID?
    private var activeSendProgress: Progress?
    private var progressObservation: NSKeyValueObservation?
    private var lastSpeedSampleTime = Date()
    private var lastSpeedSampleBytes: Int64 = 0

    override init() {
        let savedName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.localPeerID = MCPeerID(displayName: savedName.isEmpty ? String(localized: "鱼听设备") : savedName)
        super.init()
    }

    func attach(library: BookLibraryStore, player: AudioPlayerManager) {
        self.library = library
        self.player = player
    }

    func startDiscovery() {
        guard !isActive else { return }
        let newSession = MCSession(peer: localPeerID, securityIdentity: nil, encryptionPreference: .required)
        newSession.delegate = self

        let newAdvertiser = MCNearbyServiceAdvertiser(peer: localPeerID, discoveryInfo: ["app": "yuting"], serviceType: Self.serviceType)
        newAdvertiser.delegate = self

        let newBrowser = MCNearbyServiceBrowser(peer: localPeerID, serviceType: Self.serviceType)
        newBrowser.delegate = self

        session = newSession
        advertiser = newAdvertiser
        browser = newBrowser

        newAdvertiser.startAdvertisingPeer()
        newBrowser.startBrowsingForPeers()
        isActive = true
        errorMessage = nil
        statusMessage = String(localized: "正在搜索附近的「鱼听」设备...")
    }

    func stopDiscovery() {
        advertiser?.stopAdvertisingPeer()
        browser?.stopBrowsingForPeers()
        session?.disconnect()

        advertiser = nil
        browser = nil
        session = nil
        isActive = false
        discoveredPeers = []
        connectedPeers = []
        incomingOffer = nil
        cleanupTransferState()
    }

    func invitePeer(_ peer: MCPeerID) {
        guard let session, let browser else { return }
        statusMessage = String(localized: "正在向「\(peer.displayName)」发起连接...")
        browser.invitePeer(peer, to: session, withContext: nil, timeout: 25)
    }

    func sendBook(_ book: BookManifest, chapterIds: Set<String>?, to peer: MCPeerID) {
        guard let library, let session else {
            errorMessage = String(localized: "当前未建立 P2P 连接。")
            return
        }
        guard activeTransfer == nil && pendingOutbound == nil else {
            errorMessage = String(localized: "当前已有传书任务正在进行。")
            return
        }

        let bookDir = library.bookDirectory(for: book.bookId)
        let transferId = UUID().uuidString
        let readyCount = chapterIds?.count ?? library.downloadedChapterCount(for: book)
        statusMessage = String(localized: "正在准备《\(book.title)》传输清单...")

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let rawEntries = try await BookPackageArchiver.collectExportEntriesAsync(
                    book: book,
                    chapterIds: chapterIds,
                    bookDirectory: bookDir
                )
                guard self.session === session, self.activeTransfer == nil, self.pendingOutbound == nil else { return }
                let mappedEntries = rawEntries.map { (relativePath: $0.relativePath, url: $0.url, bytes: Int64($0.size)) }
                let descriptors = mappedEntries.map { P2PFileDescriptor(relativePath: $0.relativePath, bytes: $0.bytes) }
                let totalBytes = descriptors.reduce(Int64(0)) { $0 + $1.bytes }

                self.pendingOutbound = (transferId, peer, book, mappedEntries)
                self.activePeerID = peer
                let msg = P2PControlMessage.offer(
                    transferId: transferId,
                    bookId: book.bookId,
                    bookTitle: book.title,
                    bookAuthor: book.author,
                    chapterCount: max(1, readyCount),
                    totalBytes: totalBytes,
                    files: descriptors
                )
                try self.sendControl(msg, to: peer, via: session)
                self.statusMessage = String(localized: "已向「\(peer.displayName)」发送传书请求，等待对方确认...")
            } catch {
                self.pendingOutbound = nil
                self.activePeerID = nil
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func respondToOffer(accept: Bool) {
        guard let offer = incomingOffer, let session, let library else {
            incomingOffer = nil
            return
        }
        incomingOffer = nil

        if !accept {
            try? sendControl(.reject(transferId: offer.id), to: offer.peer, via: session)
            statusMessage = String(localized: "已拒绝接收《\(offer.bookTitle)》。")
            return
        }

        guard YuTingPathSafety.isValidBookId(offer.bookId) else {
            try? sendControl(.reject(transferId: offer.id), to: offer.peer, via: session)
            errorMessage = String(localized: "传书包含无效书籍标识：\(offer.bookId)")
            return
        }

        let fm = FileManager.default
        let destDir = library.bookDirectory(for: offer.bookId)
        guard YuTingPathSafety.isDescendant(destDir, ofRoot: library.rootDirectory) else {
            try? sendControl(.reject(transferId: offer.id), to: offer.peer, via: session)
            errorMessage = String(localized: "不安全的目标书籍路径。")
            return
        }

        var skipPaths: [String] = []
        var expectedBytes: Int64 = 0
        var expectedFiles = 0
        var sizeByPath: [String: Int64] = [:]

        for file in offer.files {
            guard BookPackageArchiver.isSafeRelativePath(file.relativePath) else {
                try? sendControl(.reject(transferId: offer.id), to: offer.peer, via: session)
                errorMessage = String(localized: "传书包含不安全文件路径：\(file.relativePath)")
                return
            }
            sizeByPath[file.relativePath] = file.bytes
            if file.relativePath != "book.json" {
                let localURL = destDir.appendingPathComponent(file.relativePath)
                let localBytes = (try? fm.attributesOfItem(atPath: localURL.path)[.size] as? NSNumber)?.int64Value ?? -1
                if localBytes == file.bytes && localBytes > 0 {
                    skipPaths.append(file.relativePath)
                    continue
                }
            }
            expectedBytes += file.bytes
            expectedFiles += 1
        }

        let stagingDir = fm.temporaryDirectory.appendingPathComponent("YuTingP2P_\(offer.id)", isDirectory: true)
        try? fm.removeItem(at: stagingDir)
        try? fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        activeReceivingMeta = ReceivingMeta(
            offer: offer,
            stagingDir: stagingDir,
            fileSizeByPath: sizeByPath,
            expectedBytes: max(1, expectedBytes),
            finishedFileBytes: 0,
            gate: P2PReceiveCompletionGate(expectedFiles: expectedFiles)
        )
        activePeerID = offer.peer
        transferProgress.reset(
            totalBytes: max(1, expectedBytes),
            totalFiles: max(1, expectedFiles),
            currentFileName: String(localized: "准备接收...")
        )
        activeTransfer = P2PTransferState(
            id: offer.id,
            direction: .receiving,
            peerName: offer.peer.displayName,
            bookTitle: offer.bookTitle
        )
        UIApplication.shared.isIdleTimerDisabled = true
        lastSpeedSampleTime = Date()
        lastSpeedSampleBytes = 0

        do {
            try sendControl(.accept(transferId: offer.id, skipRelativePaths: skipPaths), to: offer.peer, via: session)
            statusMessage = String(localized: "正在从「\(offer.peer.displayName)」接收《\(offer.bookTitle)》...")
        } catch {
            cleanupTransferState()
            errorMessage = String(localized: "回复确认失败：\(error.localizedDescription)")
        }
    }

    func cancelActiveTransfer() {
        activeSendProgress?.cancel()
        activeSendProgress = nil
        guard let transfer = activeTransfer, let session else {
            cleanupTransferState()
            return
        }
        if let pending = pendingOutbound, pending.transferId == transfer.id {
            try? sendControl(.cancel(transferId: transfer.id), to: pending.peer, via: session)
        } else if let recv = activeReceivingMeta, recv.offer.id == transfer.id {
            try? sendControl(.cancel(transferId: transfer.id), to: recv.offer.peer, via: session)
        }
        statusMessage = String(localized: "已取消传输。")
        cleanupTransferState()
    }

    private func sendControl(_ message: P2PControlMessage, to peer: MCPeerID, via session: MCSession) throws {
        let data = try JSONEncoder().encode(message)
        try session.send(data, toPeers: [peer], with: .reliable)
    }

    private func beginSendingFiles(transferId: String, skipPaths: Set<String>) {
        guard let pending = pendingOutbound,
              pending.transferId == transferId,
              session != nil else { return }

        let filesToSend = pending.entries.filter { !skipPaths.contains($0.relativePath) }
        let totalBytes = max(1, filesToSend.reduce(Int64(0)) { $0 + $1.bytes })

        transferProgress.reset(
            totalBytes: totalBytes,
            totalFiles: max(1, filesToSend.count),
            currentFileName: String(localized: "开始发送...")
        )
        activeTransfer = P2PTransferState(
            id: transferId,
            direction: .sending,
            peerName: pending.peer.displayName,
            bookTitle: pending.book.title
        )
        activePeerID = pending.peer
        UIApplication.shared.isIdleTimerDisabled = true
        lastSpeedSampleTime = Date()
        lastSpeedSampleBytes = 0

        Task { @MainActor [weak self] in
            guard let self else { return }
            var accumulatedBytes: Int64 = 0
            for (idx, item) in filesToSend.enumerated() {
                guard self.activeTransfer?.id == transferId,
                      let activeSession = self.session else {
                    return
                }
                self.transferProgress.currentFileName = (item.relativePath as NSString).lastPathComponent
                let resourceName = "\(transferId)|\(item.relativePath)"

                let success = await self.sendSingleResource(
                    session: activeSession,
                    fileURL: item.url,
                    resourceName: resourceName,
                    peer: pending.peer,
                    baseBytes: accumulatedBytes,
                    fileBytes: item.bytes
                )
                guard success else {
                    if self.activeTransfer?.id == transferId {
                        self.errorMessage = String(localized: "发送文件失败：\(item.relativePath)")
                        self.cleanupTransferState()
                    }
                    return
                }
                accumulatedBytes += item.bytes
                self.transferProgress.completedFiles = idx + 1
                self.transferProgress.completedBytes = min(self.transferProgress.totalBytes, accumulatedBytes)
            }

            if self.activeTransfer?.id == transferId, let activeSession = self.session {
                try? self.sendControl(.completed(transferId: transferId), to: pending.peer, via: activeSession)
                self.statusMessage = String(localized: "《\(pending.book.title)》已成功点对点发送给「\(pending.peer.displayName)」！")
                self.cleanupTransferState()
            }
        }
    }

    private func sendSingleResource(
        session: MCSession,
        fileURL: URL,
        resourceName: String,
        peer: MCPeerID,
        baseBytes: Int64,
        fileBytes: Int64
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            var resumed = false
            let finish: (Bool) -> Void = { ok in
                Task { @MainActor in
                    guard !resumed else { return }
                    resumed = true
                    self.progressObservation?.invalidate()
                    self.progressObservation = nil
                    self.activeSendProgress = nil
                    continuation.resume(returning: ok)
                }
            }

            let progress = session.sendResource(at: fileURL, withName: resourceName, toPeer: peer) { error in
                finish(error == nil)
            }

            if let progress {
                self.activeSendProgress = progress
                let throttle = KVOProgressThrottle()
                self.progressObservation = progress.observe(\.fractionCompleted, options: [.new]) { [weak self] prog, _ in
                    let fraction = prog.fractionCompleted
                    guard throttle.shouldEmit(fractionCompleted: fraction) else { return }
                    let doneInFile = Int64(Double(fileBytes) * fraction)
                    Task { @MainActor [weak self] in
                        self?.updateTransferProgress(totalCompletedBytes: baseBytes + doneInFile)
                    }
                }
            } else {
                finish(false)
            }
        }
    }

    private func updateTransferProgress(totalCompletedBytes: Int64) {
        guard activeTransfer != nil else { return }
        let clamped = min(transferProgress.totalBytes, max(0, totalCompletedBytes))
        transferProgress.completedBytes = clamped
        let now = Date()
        let dt = now.timeIntervalSince(lastSpeedSampleTime)
        if dt >= 0.45 {
            let deltaBytes = max(0, clamped - lastSpeedSampleBytes)
            transferProgress.speedBytesPerSec = Double(deltaBytes) / dt
            lastSpeedSampleTime = now
            lastSpeedSampleBytes = clamped
        }
    }

    private func handleControlMessage(_ data: Data, from peer: MCPeerID) {
        guard let msg = try? JSONDecoder().decode(P2PControlMessage.self, from: data) else { return }

        switch msg {
        case let .offer(transferId, bookId, bookTitle, bookAuthor, chapterCount, totalBytes, files):
            incomingOffer = P2PIncomingOffer(
                id: transferId,
                peer: peer,
                bookId: bookId,
                bookTitle: bookTitle,
                bookAuthor: bookAuthor,
                chapterCount: chapterCount,
                totalBytes: totalBytes,
                files: files
            )

        case let .accept(transferId, skipRelativePaths):
            statusMessage = String(localized: "对方已接受，正在高速直传...")
            beginSendingFiles(transferId: transferId, skipPaths: Set(skipRelativePaths))

        case let .reject(transferId):
            if pendingOutbound?.transferId == transferId {
                statusMessage = String(localized: "「\(peer.displayName)」拒绝了本次传书。")
                cleanupTransferState()
            }

        case let .cancel(transferId):
            if activeTransfer?.id == transferId || pendingOutbound?.transferId == transferId {
                statusMessage = String(localized: "对方已取消传书。")
                cleanupTransferState()
            }

        case let .completed(transferId):
            guard var recv = activeReceivingMeta, recv.offer.id == transferId else { return }
            recv.gate.markCompletedSignal()
            activeReceivingMeta = recv
            tryFinalizeReceivedBookIfReady()
        }
    }

    /// 消除 `.completed` 控制消息与最后到达资源回调之间的竞态：
    /// 必须同时收到 `.completed` 信号且全部预期文件已落地 `stagingDir` 后，才合并落盘。
    private func tryFinalizeReceivedBookIfReady() {
        guard var recv = activeReceivingMeta,
              let library,
              recv.gate.consumeFinalizeTriggerIfReady() else {
            return
        }

        activeReceivingMeta = recv
        let stagingDir = recv.stagingDir
        let bookId = recv.offer.bookId
        let bookTitle = recv.offer.bookTitle
        let destDir = library.bookDirectory(for: bookId)

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                guard YuTingPathSafety.isValidBookId(bookId),
                      YuTingPathSafety.isDescendant(destDir, ofRoot: library.rootDirectory) else {
                    throw BookPackageError.unsafeRelativePath(bookId)
                }
                try await Task.detached(priority: .userInitiated) {
                    try BookPackageArchiver.mergeDirectory(from: stagingDir, to: destDir, moveFromStaging: true)
                }.value
                try? FileManager.default.removeItem(at: stagingDir)
                library.reloadBook(bookId)
                if let updated = library.books.first(where: { $0.bookId == bookId }) {
                    player?.refreshBook(updated)
                }
                self.statusMessage = String(localized: "已成功接收并离线保存《\(bookTitle)》！")
            } catch {
                try? FileManager.default.removeItem(at: stagingDir)
                self.errorMessage = String(localized: "保存接收书籍失败：\(error.localizedDescription)")
            }
            self.cleanupTransferState()
        }
    }

    private func cleanupTransferState() {
        activeSendProgress?.cancel()
        activeSendProgress = nil
        progressObservation?.invalidate()
        progressObservation = nil
        pendingOutbound = nil
        activePeerID = nil
        if let staging = activeReceivingMeta?.stagingDir {
            try? FileManager.default.removeItem(at: staging)
        }
        activeReceivingMeta = nil
        activeTransfer = nil
        transferProgress.reset()
        UIApplication.shared.isIdleTimerDisabled = false
    }
}

extension P2PTransferService: MCSessionDelegate {
    nonisolated func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        let connected = session.connectedPeers
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.connectedPeers = connected
            switch state {
            case .connected:
                self.statusMessage = String(localized: "已与「\(peerID.displayName)」建立点对点连接")
            case .notConnected:
                // 仅当断开的 peer 正是当前传输对端时中止传输，不受无关设备断连影响
                if self.activeTransfer != nil && self.activePeerID == peerID && !connected.contains(peerID) {
                    self.errorMessage = String(localized: "与「\(peerID.displayName)」的连接已断开。")
                    self.cleanupTransferState()
                }
            case .connecting:
                self.statusMessage = String(localized: "正在连接「\(peerID.displayName)」...")
            @unknown default:
                break
            }
        }
    }

    nonisolated func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        Task { @MainActor [weak self] in
            self?.handleControlMessage(data, from: peerID)
        }
    }

    nonisolated func session(
        _ session: MCSession,
        didStartReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        with progress: Progress
    ) {
        let parts = resourceName.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        let transferId = parts[0]
        let relPath = parts[1]

        Task { @MainActor [weak self] in
            guard let self,
                  let recv = self.activeReceivingMeta,
                  recv.offer.id == transferId else { return }
            self.transferProgress.currentFileName = (relPath as NSString).lastPathComponent
            let fileBytes = recv.fileSizeByPath[relPath] ?? 0
            let baseBytes = recv.finishedFileBytes

            self.progressObservation?.invalidate()
            let throttle = KVOProgressThrottle()
            self.progressObservation = progress.observe(\.fractionCompleted, options: [.new]) { [weak self] prog, _ in
                let fraction = prog.fractionCompleted
                guard throttle.shouldEmit(fractionCompleted: fraction) else { return }
                let done = baseBytes + Int64(Double(fileBytes) * fraction)
                Task { @MainActor [weak self] in
                    self?.updateTransferProgress(totalCompletedBytes: done)
                }
            }
        }
    }

    nonisolated func session(
        _ session: MCSession,
        didFinishReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        at localURL: URL?,
        withError error: Error?
    ) {
        let parts = resourceName.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        let transferId = parts[0]
        let relPath = parts[1]

        // 同步移动临时文件，避免回调返回后系统清理临时目录
        var tempSavedURL: URL?
        var moveError: Error?
        if error == nil, let localURL, BookPackageArchiver.isSafeRelativePath(relPath) {
            let safeTmp = FileManager.default.temporaryDirectory.appendingPathComponent("yt_recv_\(UUID().uuidString)")
            do {
                try FileManager.default.moveItem(at: localURL, to: safeTmp)
                tempSavedURL = safeTmp
            } catch {
                moveError = error
            }
        }

        Task { @MainActor [weak self] in
            guard let self,
                  var recv = self.activeReceivingMeta,
                  recv.offer.id == transferId else {
                if let tempSavedURL { try? FileManager.default.removeItem(at: tempSavedURL) }
                return
            }

            if let err = error ?? moveError {
                self.errorMessage = String(localized: "接收文件失败：\(err.localizedDescription)")
                if let tempSavedURL { try? FileManager.default.removeItem(at: tempSavedURL) }
                self.cleanupTransferState()
                return
            }

            if let tempSavedURL {
                let target = recv.stagingDir.appendingPathComponent(relPath)
                let fm = FileManager.default
                do {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                    try fm.moveItem(at: tempSavedURL, to: target)
                } catch {
                    try? fm.removeItem(at: tempSavedURL)
                    self.errorMessage = String(localized: "写入接收文件失败：\(error.localizedDescription)")
                    self.cleanupTransferState()
                    return
                }

                let fileBytes = recv.fileSizeByPath[relPath] ?? 0
                recv.finishedFileBytes += fileBytes
                recv.gate.markFileFinished(relativePath: relPath)
                self.activeReceivingMeta = recv
                self.transferProgress.completedFiles = recv.gate.finishedFiles.count
                self.transferProgress.completedBytes = min(self.transferProgress.totalBytes, recv.finishedFileBytes)
                self.tryFinalizeReceivedBookIfReady()
            }
        }
    }

    nonisolated func session(
        _ session: MCSession,
        didReceive stream: InputStream,
        withName streamName: String,
        fromPeer peerID: MCPeerID
    ) {}
}

extension P2PTransferService: MCNearbyServiceAdvertiserDelegate {
    nonisolated func advertiser(
        _ advertiser: MCNearbyServiceAdvertiser,
        didReceiveInvitationFromPeer peerID: MCPeerID,
        withContext context: Data?,
        invitationHandler: @escaping (Bool, MCSession?) -> Void
    ) {
        Task { @MainActor [weak self] in
            guard let self, let session = self.session else {
                invitationHandler(false, nil)
                return
            }
            invitationHandler(true, session)
        }
    }

    nonisolated func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        Task { @MainActor [weak self] in
            self?.errorMessage = String(localized: "无法开启附近设备广播（请检查本地网络权限）：\(error.localizedDescription)")
        }
    }
}

extension P2PTransferService: MCNearbyServiceBrowserDelegate {
    nonisolated func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        Task { @MainActor [weak self] in
            guard let self, peerID != self.localPeerID else { return }
            if !self.discoveredPeers.contains(peerID) {
                self.discoveredPeers.append(peerID)
            }
        }
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        Task { @MainActor [weak self] in
            self?.discoveredPeers.removeAll { $0 == peerID }
        }
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        Task { @MainActor [weak self] in
            self?.errorMessage = String(localized: "搜索附近设备失败：\(error.localizedDescription)")
        }
    }
}
