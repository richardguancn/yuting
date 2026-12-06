import Combine
import Foundation
import UIKit

@MainActor
final class SyncTransferProgress: ObservableObject {
    @Published var bookId: String?
    @Published var progress: Double?
    @Published var message: String = ""

    func update(bookId: String?, progress: Double?, message: String) {
        self.bookId = bookId
        self.progress = progress
        self.message = message
    }

    func reset() {
        bookId = nil
        progress = nil
        message = ""
    }
}

/// 在并发章下载中对共享插图去重，避免多章重复下载并并发写入同一路径。
private actor ImageDownloadCoordinator {
    private var inFlight: [String: Task<Void, Error>] = [:]

    func ensureImage(
        relativePath: String,
        targetURL: URL,
        remoteURL: URL,
        session: URLSession
    ) async throws {
        if FileManager.default.fileExists(atPath: targetURL.path) {
            return
        }
        if let existing = inFlight[relativePath] {
            try await existing.value
            return
        }
        let task = Task {
            let (data, response) = try await session.data(from: remoteURL)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
            try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: targetURL, options: .atomic)
        }
        inFlight[relativePath] = task
        defer { inFlight.removeValue(forKey: relativePath) }
        try await task.value
    }
}

@MainActor
final class SyncService: ObservableObject {
    enum DownloadStatus {
        case downloading
        case paused(String)
        case failed(String)
        case completed
    }

    @Published private(set) var remoteBooks: [RemoteBookDTO] = []
    @Published private(set) var isLoadingList = false
    @Published private(set) var downloadingBookId: String?
    @Published private(set) var downloadStatuses: [String: DownloadStatus] = [:]
    @Published private(set) var unfinishedBookIds: Set<String> = []
    @Published private(set) var connectionError: String?

    let activeProgress = SyncTransferProgress()

    private var currentDownload: Task<Void, Never>?
    private var downloadToken: UUID?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var pauseMessage = ""
    private var chapterBytes: [String: Int64] = [:]
    private var downloadedBytes: Int64 = 0
    private var lastProgressPublishUptime: TimeInterval = 0

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 300
        cfg.allowsCellularAccess = false
        return URLSession(configuration: cfg)
    }()

    func normalizedBaseURL(_ raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if !trimmed.hasPrefix("http://") && !trimmed.hasPrefix("https://") {
            trimmed = "http://" + trimmed
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard let url = URL(string: trimmed), url.host != nil else { return nil }
        return url
    }

    func fetchBooks(from serverString: String) async {
        guard !isLoadingList, downloadingBookId == nil else { return }
        guard let base = normalizedBaseURL(serverString) else {
            connectionError = String(localized: "请输入有效的 Mac 书库地址。")
            return
        }
        isLoadingList = true
        connectionError = nil
        defer { isLoadingList = false }

        do {
            remoteBooks = try await fetchCatalog(base)
        } catch {
            connectionError = String(localized: "无法连接 Mac：\(error.localizedDescription)")
        }
    }

    func refreshUnfinishedDownloads(for books: [RemoteBookDTO], store: BookLibraryStore) {
        let fm = FileManager.default
        let next = Set(books.compactMap { book -> String? in
            let marker = pauseMarker(in: store.bookDirectory(for: book.bookId))
            return fm.fileExists(atPath: marker.path) ? book.bookId : nil
        })
        if unfinishedBookIds != next {
            unfinishedBookIds = next
        }
    }

    func pauseDownload() {
        pauseMessage = String(localized: "已暂停，点“继续下载”可接着传。")
        currentDownload?.cancel()
    }

    func syncBook(_ remote: RemoteBookDTO, serverString: String, store: BookLibraryStore) async {
        guard currentDownload == nil, !isLoadingList else { return }
        guard let base = normalizedBaseURL(serverString) else {
            downloadStatuses[remote.bookId] = .failed(String(localized: "请输入有效的 Mac 书库地址。"))
            return
        }
        downloadingBookId = remote.bookId
        connectionError = nil
        lastProgressPublishUptime = 0
        activeProgress.update(bookId: remote.bookId, progress: nil, message: String(localized: "正在同步目录…"))
        downloadStatuses[remote.bookId] = .downloading
        pauseMessage = ""
        chapterBytes = [:]
        downloadedBytes = 0
        let token = UUID()
        downloadToken = token

        let app = UIApplication.shared
        let wasIdleTimerDisabled = app.isIdleTimerDisabled
        app.isIdleTimerDisabled = true
        backgroundTask = app.beginBackgroundTask(withName: String(localized: "Mac 书库下载")) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pauseMessage = String(localized: "已保存下载进度。解锁后点“继续下载”即可接着传。")
                self.currentDownload?.cancel()
                self.endBackgroundTask()
            }
        }

        let task = Task {
            await downloadBook(remote.bookId, base: base, token: token, store: store)
        }
        currentDownload = task
        await task.value
        endBackgroundTask()
        app.isIdleTimerDisabled = wasIdleTimerDisabled
        currentDownload = nil
        downloadingBookId = nil
        activeProgress.reset()
        let hasMarker = FileManager.default.fileExists(atPath: pauseMarker(in: store.bookDirectory(for: remote.bookId)).path)
        if hasMarker {
            unfinishedBookIds.insert(remote.bookId)
        } else {
            unfinishedBookIds.remove(remote.bookId)
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func downloadBook(_ bookId: String, base: URL, token: UUID, store: BookLibraryStore) async {
        let fm = FileManager.default
        let bookDir = store.bookDirectory(for: bookId)
        let marker = pauseMarker(in: bookDir)
        let hadExistingBook = fm.fileExists(atPath: bookDir.appendingPathComponent("book.json").path)
        defer {
            downloadToken = nil
            store.reloadBook(bookId)
        }
        do {
            guard YuTingPathSafety.isValidBookId(bookId),
                  YuTingPathSafety.isDescendant(bookDir, ofRoot: store.rootDirectory) else {
                throw URLError(.badServerResponse)
            }

            let books = try await fetchCatalog(base)
            guard let remote = books.first(where: { $0.bookId == bookId }) else {
                // 若 Mac 上已删除该书，同时清理残余断点 marker 防止永久幽灵“继续下载”
                try? fm.removeItem(at: marker)
                downloadStatuses[bookId] = .failed(String(localized: "Mac 上找不到这本书，请重新连接书库。"))
                return
            }
            remoteBooks = books

            let manifestURL = bookDir.appendingPathComponent("book.json")
            let manifestData = try await Self.downloadData(from: try Self.remoteFile(remote.bookJsonUrl, at: base), with: session)
            let manifest = try JSONDecoder().decode(BookManifest.self, from: manifestData)
            guard manifest.bookId == bookId else { throw URLError(.badServerResponse) }

            let remoteGroups = [(manifest.chapters, remote.chapters)] + (remote.voiceVersions ?? []).map { version in
                (manifest.voiceVersions?.first(where: { $0.id == version.id })?.chapters ?? [], version.chapters)
            }
            let downloads = try remoteGroups.flatMap { metadata, chapters in
                try chapters.filter(\.canDownload).map { chapter in
                    guard let meta = metadata.first(where: { $0.id == chapter.id }) else {
                        throw URLError(.badServerResponse)
                    }
                    return (chapter, meta)
                }
            }
            guard !downloads.isEmpty else { throw URLError(.fileDoesNotExist) }

            try fm.createDirectory(at: bookDir, withIntermediateDirectories: true)
            try Data().write(to: marker, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])

            if let coverPath = remote.coverUrl, let coverName = manifest.coverImage {
                let cover = try Self.localFile(coverName, in: bookDir)
                if !fm.fileExists(atPath: cover.path) {
                    let data = try await Self.downloadData(from: try Self.remoteFile(coverPath, at: base), with: session)
                    try data.write(to: cover, options: .atomic)
                }
            }

            let total = downloads.reduce(Int64(0)) { sum, download in
                sum + (download.0.ready ? Int64(download.0.audioBytes) : 0)
            }
            lastProgressPublishUptime = 0
            activeProgress.update(bookId: bookId, progress: 0, message: String(localized: "正在下载正文和插图…"))
            downloadStatuses[bookId] = .downloading

            let maxParallel = 3
            let session = self.session
            let imageCoordinator = ImageDownloadCoordinator()
            let reportProgress: @Sendable (String, Int64) -> Void = { [weak self] chapterId, bytes in
                Task { @MainActor in
                    self?.updateProgress(bytes, chapterId: chapterId, total: total, token: token)
                }
            }
            var chapters = downloads.makeIterator()
            var anyChapterSaved = false

            try await withThrowingTaskGroup(of: Void.self) { group in
                var inFlight = 0
                var finished = 0
                while let (chapter, meta) = chapters.next() {
                    try Task.checkCancellation()
                    group.addTask {
                        let align = try Self.localFile(meta.alignmentFile, in: bookDir)
                        let alignment = try await Self.downloadData(from: try Self.remoteFile(chapter.alignmentUrl, at: base), with: session)
                        let content = try JSONDecoder().decode(ChapterAlignment.self, from: alignment)
                        for file in content.imageFiles.sorted() {
                            guard ChapterAlignment.isImageFile(file) else { throw URLError(.badServerResponse) }
                            let image = try Self.localFile(file, in: bookDir)
                            let remoteImg = try Self.remoteFile("books/\(bookId)/\(file)", at: base)
                            try await imageCoordinator.ensureImage(
                                relativePath: file,
                                targetURL: image,
                                remoteURL: remoteImg,
                                session: session
                            )
                        }
                        if chapter.ready {
                            let audio = LANAudioDownload(
                                source: try Self.remoteFile(chapter.audioUrl, at: base),
                                destination: try Self.localFile(meta.audioFile, in: bookDir),
                                byteCount: Int64(chapter.audioBytes),
                                entityTag: chapter.audioETag
                            )
                            try await audio.fetch { bytes in reportProgress(meta.audioFile, bytes) }
                        }
                        try FileManager.default.createDirectory(at: align.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try alignment.write(to: align, options: .atomic)
                    }
                    inFlight += 1
                    if inFlight == maxParallel {
                        _ = try await group.next()
                        anyChapterSaved = true
                        inFlight -= 1
                        finished += 1
                        updateReadingProgress(finished, chapterCount: downloads.count, audioBytes: total, bookId: bookId)
                    }
                }
                while let _ = try await group.next() {
                    anyChapterSaved = true
                    finished += 1
                    updateReadingProgress(finished, chapterCount: downloads.count, audioBytes: total, bookId: bookId)
                }
            }
            try Task.checkCancellation()
            if !hadExistingBook && !anyChapterSaved {
                throw URLError(.cannotCreateFile)
            }

            if let current = try? Data(contentsOf: manifestURL),
               let existing = try? JSONDecoder().decode(BookManifest.self, from: current),
               existing.voiceVersions?.isEmpty == false {
                var updated = manifest
                updated.preserveVoiceVersions(from: existing)
                try JSONEncoder().encode(updated).write(to: manifestURL, options: .atomic)
            } else {
                try manifestData.write(to: manifestURL, options: .atomic)
            }
            try? fm.removeItem(at: marker)
            downloadStatuses[bookId] = .completed
        } catch {
            if !hadExistingBook && !fm.fileExists(atPath: bookDir.appendingPathComponent("book.json").path) {
                // 全新书若尚未写下有效章节/清单就中断，避免留下无 book.json 幽灵目录和无效 marker
                try? fm.removeItem(at: marker)
            }
            if Task.isCancelled {
                downloadStatuses[bookId] = .paused(pauseMessage)
            } else {
                downloadStatuses[bookId] = .failed(String(localized: "下载中断：\(error.localizedDescription)"))
            }
        }
    }

    private func updateReadingProgress(_ completed: Int, chapterCount: Int, audioBytes: Int64, bookId: String) {
        guard audioBytes == 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard completed >= chapterCount || now - lastProgressPublishUptime >= 0.15 else { return }
        lastProgressPublishUptime = now
        activeProgress.update(
            bookId: bookId,
            progress: Double(completed) / Double(chapterCount),
            message: String(localized: "正在同步正文和插图（\(completed)/\(chapterCount) 章）")
        )
    }

    private func updateProgress(_ bytes: Int64, chapterId: String, total: Int64, token: UUID) {
        guard token == downloadToken, total > 0, let bookId = downloadingBookId else { return }
        let previous = chapterBytes.updateValue(bytes, forKey: chapterId) ?? 0
        downloadedBytes += bytes - previous
        let now = ProcessInfo.processInfo.systemUptime
        guard downloadedBytes >= total || now - lastProgressPublishUptime >= 0.2 else { return }
        lastProgressPublishUptime = now
        activeProgress.update(
            bookId: bookId,
            progress: min(1, Double(downloadedBytes) / Double(total)),
            message: String(localized: "已传输 \(TimeFormatter.fileSizeSummary(bytes: Int(downloadedBytes))) / \(TimeFormatter.fileSizeSummary(bytes: Int(total)))")
        )
    }

    private func pauseMarker(in bookDir: URL) -> URL {
        bookDir.appendingPathComponent(".lan-sync-in-progress")
    }

    private func fetchCatalog(_ base: URL) async throws -> [RemoteBookDTO] {
        let data = try await Self.downloadData(from: base.appendingPathComponent("api/books"), with: session)
        return try JSONDecoder().decode(RemoteBooksResponse.self, from: data).books
    }

    private nonisolated static func remoteFile(_ path: String, at base: URL) throws -> URL {
        guard let url = YuTingPathSafety.resolveRemoteURL(baseURL: base, relativeOrEncodedPath: path) else {
            throw URLError(.badURL)
        }
        return url
    }

    private nonisolated static func localFile(_ path: String, in directory: URL) throws -> URL {
        guard YuTingPathSafety.isSafeRelativePath(path) else {
            throw URLError(.badServerResponse)
        }
        let target = directory.appendingPathComponent(path)
        guard YuTingPathSafety.isDescendant(target, ofRoot: directory) else {
            throw URLError(.badServerResponse)
        }
        return target.standardizedFileURL
    }

    private nonisolated static func downloadData(from url: URL, with session: URLSession) async throws -> Data {
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}
