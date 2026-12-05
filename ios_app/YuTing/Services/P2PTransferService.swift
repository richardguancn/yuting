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
    var totalFiles: Int
    var completedFiles: Int
    var totalBytes: Int64
    var completedBytes: Int64
    var currentFileName: String
    var speedBytesPerSec: Double

    var fraction: Double {
        guard totalBytes > 0 else { return totalFiles > 0 ? Double(completedFiles) / Double(totalFiles) : 0 }
        return min(1.0, max(0.0, Double(completedBytes) / Double(totalBytes)))
    }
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
final class P2PTransferService: NSObject, ObservableObject {
    static let serviceType = "yuting-p2p"

    @Published private(set) var isActive = false
    @Published private(set) var discoveredPeers: [MCPeerID] = []
    @Published private(set) var connectedPeers: [MCPeerID] = []
    @Published var incomingOffer: P2PIncomingOffer?
    @Published private(set) var activeTransfer: P2PTransferState?
    @Published var statusMessage: String?
    @Published var errorMessage: String?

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

    private var activeReceivingMeta: (
        offer: P2PIncomingOffer,
        stagingDir: URL,
        expectedBytes: Int64,
        expectedFiles: Int,
        finishedFileBytes: Int64,
        finishedFileCount: Int
    )?

    private var progressObservation: NSKeyValueObservation?
    private var lastSpeedSampleTime = Date()
    private var lastSpeedSampleBytes: Int64 = 0

    override init() {
        let savedName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.localPeerID = MCPeerID(displayName: savedName.isEmpty ? "鱼听设备" : savedName)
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
        statusMessage = "正在搜索附近的「鱼听」设备..."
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
        statusMessage = "正在向「\(peer.displayName)」发起连接..."
        browser.invitePeer(peer, to: session, withContext: nil, timeout: 25)
    }

    func sendBook(_ book: BookManifest, chapterIds: Set<String>?, to peer: MCPeerID) {
        guard let library, let session else {
            errorMessage = "当前未建立 P2P 连接。"
            return
        }
        guard activeTransfer == nil && pendingOutbound == nil else {
            errorMessage = "当前已有传书任务正在进行。"
            return
        }

        do {
            let bookDir = library.bookDirectory(for: book.bookId)
            let rawEntries = try BookPackageArchiver.collectExportEntries(
                book: book,
                chapterIds: chapterIds,
                bookDirectory: bookDir
            )
            let mappedEntries = rawEntries.map { (relativePath: $0.relativePath, url: $0.url, bytes: Int64($0.size)) }
            let descriptors = mappedEntries.map { P2PFileDescriptor(relativePath: $0.relativePath, bytes: $0.bytes) }
            let totalBytes = descriptors.reduce(Int64(0)) { $0 + $1.bytes }
            let transferId = UUID().uuidString

            pendingOutbound = (transferId, peer, book, mappedEntries)
            let msg = P2PControlMessage.offer(
                transferId: transferId,
                bookId: book.bookId,
                bookTitle: book.title,
                bookAuthor: book.author,
                chapterCount: chapterIds?.count ?? book.chapters.count,
                totalBytes: totalBytes,
                files: descriptors
            )
            try sendControl(msg, to: peer, via: session)
            statusMessage = "已向「\(peer.displayName)」发送传书请求，等待对方确认..."
        } catch {
            pendingOutbound = nil
            errorMessage = error.localizedDescription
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
            statusMessage = "已拒绝接收《\(offer.bookTitle)》。"
            return
        }

        // 计算本地已存在且字节大小一致的文件，支持增量跳过
        let fm = FileManager.default
        let destDir = library.bookDirectory(for: offer.bookId)
        var skipPaths: [String] = []
        var expectedBytes: Int64 = 0
        var expectedFiles = 0

        for file in offer.files {
            if file.relativePath != "book.json" && BookPackageArchiver.isSafeRelativePath(file.relativePath) {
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

        activeReceivingMeta = (
            offer: offer,
            stagingDir: stagingDir,
            expectedBytes: max(1, expectedBytes),
            expectedFiles: max(1, expectedFiles),
            finishedFileBytes: 0,
            finishedFileCount: 0
        )
        activeTransfer = P2PTransferState(
            id: offer.id,
            direction: .receiving,
            peerName: offer.peer.displayName,
            bookTitle: offer.bookTitle,
            totalFiles: max(1, expectedFiles),
            completedFiles: 0,
            totalBytes: max(1, expectedBytes),
            completedBytes: 0,
            currentFileName: "准备接收...",
            speedBytesPerSec: 0
        )
        UIApplication.shared.isIdleTimerDisabled = true
        lastSpeedSampleTime = Date()
        lastSpeedSampleBytes = 0

        do {
            try sendControl(.accept(transferId: offer.id, skipRelativePaths: skipPaths), to: offer.peer, via: session)
            statusMessage = "正在从「\(offer.peer.displayName)」接收《\(offer.bookTitle)》..."
        } catch {
            cleanupTransferState()
            errorMessage = "回复确认失败：\(error.localizedDescription)"
        }
    }

    func cancelActiveTransfer() {
        guard let transfer = activeTransfer, let session else {
            cleanupTransferState()
            return
        }
        if let pending = pendingOutbound, pending.transferId == transfer.id {
            try? sendControl(.cancel(transferId: transfer.id), to: pending.peer, via: session)
        } else if let recv = activeReceivingMeta, recv.offer.id == transfer.id {
            try? sendControl(.cancel(transferId: transfer.id), to: recv.offer.peer, via: session)
        }
        statusMessage = "已取消传输。"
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

        activeTransfer = P2PTransferState(
            id: transferId,
            direction: .sending,
            peerName: pending.peer.displayName,
            bookTitle: pending.book.title,
            totalFiles: max(1, filesToSend.count),
            completedFiles: 0,
            totalBytes: totalBytes,
            completedBytes: 0,
            currentFileName: "开始发送...",
            speedBytesPerSec: 0
        )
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
                self.activeTransfer?.currentFileName = (item.relativePath as NSString).lastPathComponent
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
                    self.errorMessage = "发送文件失败：\(item.relativePath)"
                    self.cleanupTransferState()
                    return
                }
                accumulatedBytes += item.bytes
                self.activeTransfer?.completedFiles = idx + 1
                self.activeTransfer?.completedBytes = accumulatedBytes
            }

            if self.activeTransfer?.id == transferId, let activeSession = self.session {
                try? self.sendControl(.completed(transferId: transferId), to: pending.peer, via: activeSession)
                self.statusMessage = "《\(pending.book.title)》已成功点对点发送给「\(pending.peer.displayName)」！"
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
                    continuation.resume(returning: ok)
                }
            }

            let progress = session.sendResource(at: fileURL, withName: resourceName, toPeer: peer) { error in
                finish(error == nil)
            }

            if let progress {
                self.progressObservation = progress.observe(\.fractionCompleted, options: [.new]) { [weak self] prog, _ in
                    let doneInFile = Int64(Double(fileBytes) * prog.fractionCompleted)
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
        guard var transfer = activeTransfer else { return }
        transfer.completedBytes = min(transfer.totalBytes, max(0, totalCompletedBytes))
        let now = Date()
        let dt = now.timeIntervalSince(lastSpeedSampleTime)
        if dt >= 0.45 {
            let deltaBytes = max(0, transfer.completedBytes - lastSpeedSampleBytes)
            transfer.speedBytesPerSec = Double(deltaBytes) / dt
            lastSpeedSampleTime = now
            lastSpeedSampleBytes = transfer.completedBytes
        }
        activeTransfer = transfer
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
            statusMessage = "对方已接受，正在高速直传..."
            beginSendingFiles(transferId: transferId, skipPaths: Set(skipRelativePaths))

        case let .reject(transferId):
            if pendingOutbound?.transferId == transferId {
                statusMessage = "「\(peer.displayName)」拒绝了本次传书。"
                cleanupTransferState()
            }

        case let .cancel(transferId):
            if activeTransfer?.id == transferId || pendingOutbound?.transferId == transferId {
                statusMessage = "对方已取消传书。"
                cleanupTransferState()
            }

        case let .completed(transferId):
            finalizeReceivedBook(transferId: transferId, from: peer)
        }
    }

    private func finalizeReceivedBook(transferId: String, from peer: MCPeerID) {
        guard let recv = activeReceivingMeta, recv.offer.id == transferId, let library else {
            return
        }
        let destDir = library.bookDirectory(for: recv.offer.bookId)
        do {
            try BookPackageArchiver.mergeDirectory(from: recv.stagingDir, to: destDir)
            library.reload()
            if let updated = library.books.first(where: { $0.bookId == recv.offer.bookId }) {
                player?.refreshBook(updated)
            }
            statusMessage = "已成功接收并离线保存《\(recv.offer.bookTitle)》！"
        } catch {
            errorMessage = "保存接收书籍失败：\(error.localizedDescription)"
        }
        cleanupTransferState()
    }

    private func cleanupTransferState() {
        progressObservation?.invalidate()
        progressObservation = nil
        pendingOutbound = nil
        if let staging = activeReceivingMeta?.stagingDir {
            try? FileManager.default.removeItem(at: staging)
        }
        activeReceivingMeta = nil
        activeTransfer = nil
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
                self.statusMessage = "已与「\(peerID.displayName)」建立点对点连接"
            case .notConnected:
                if self.activeTransfer != nil && !connected.contains(peerID) {
                    self.errorMessage = "与「\(peerID.displayName)」的连接已断开。"
                    self.cleanupTransferState()
                }
            case .connecting:
                self.statusMessage = "正在连接「\(peerID.displayName)」..."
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
            self.activeTransfer?.currentFileName = (relPath as NSString).lastPathComponent
            let fileBytes = recv.offer.files.first(where: { $0.relativePath == relPath })?.bytes ?? 0
            let baseBytes = recv.finishedFileBytes

            self.progressObservation?.invalidate()
            self.progressObservation = progress.observe(\.fractionCompleted, options: [.new]) { [weak self] prog, _ in
                let done = baseBytes + Int64(Double(fileBytes) * prog.fractionCompleted)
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
        if error == nil, let localURL, BookPackageArchiver.isSafeRelativePath(relPath) {
            let safeTmp = FileManager.default.temporaryDirectory.appendingPathComponent("yt_recv_\(UUID().uuidString)")
            if (try? FileManager.default.moveItem(at: localURL, to: safeTmp)) != nil {
                tempSavedURL = safeTmp
            }
        }

        Task { @MainActor [weak self] in
            guard let self,
                  var recv = self.activeReceivingMeta,
                  recv.offer.id == transferId else {
                if let tempSavedURL { try? FileManager.default.removeItem(at: tempSavedURL) }
                return
            }

            if let error {
                self.errorMessage = "接收文件失败：\(error.localizedDescription)"
                if let tempSavedURL { try? FileManager.default.removeItem(at: tempSavedURL) }
                self.cleanupTransferState()
                return
            }

            if let tempSavedURL {
                let target = recv.stagingDir.appendingPathComponent(relPath)
                let fm = FileManager.default
                try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: target.path) { try? fm.removeItem(at: target) }
                try? fm.moveItem(at: tempSavedURL, to: target)

                let fileBytes = recv.offer.files.first(where: { $0.relativePath == relPath })?.bytes ?? 0
                recv.finishedFileBytes += fileBytes
                recv.finishedFileCount += 1
                self.activeReceivingMeta = recv
                self.activeTransfer?.completedFiles = recv.finishedFileCount
                self.activeTransfer?.completedBytes = recv.finishedFileBytes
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
            self?.errorMessage = "无法开启附近设备广播（请检查本地网络权限）：\(error.localizedDescription)"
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
            self?.errorMessage = "搜索附近设备失败：\(error.localizedDescription)"
        }
    }
}
