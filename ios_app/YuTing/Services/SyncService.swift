import Combine
import Foundation
import UIKit

@MainActor
final class SyncService: ObservableObject {
    enum DownloadStatus {
        case downloading(progress: Double?, message: String)
        case paused(String)
        case failed(String)
        case completed
    }

    @Published private(set) var remoteBooks: [RemoteBookDTO] = []
    @Published private(set) var isLoadingList = false
    @Published private(set) var downloadingBookId: String?
    @Published private(set) var downloadStatuses: [String: DownloadStatus] = [:]
    @Published private(set) var connectionError: String?

    private var currentDownload: Task<Void, Never>?
    private var downloadToken: UUID?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var pauseMessage = ""
    private var chapterBytes: [String: Int64] = [:]
    private var downloadedBytes: Int64 = 0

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
            connectionError = "请输入有效的 Mac 书库地址。"
            return
        }
        isLoadingList = true
        connectionError = nil
        defer { isLoadingList = false }

        do {
            remoteBooks = try await fetchCatalog(base)
        } catch {
            connectionError = "无法连接 Mac：\(error.localizedDescription)"
        }
    }

    func hasUnfinishedDownload(_ book: RemoteBookDTO, store: BookLibraryStore) -> Bool {
        FileManager.default.fileExists(atPath: pauseMarker(in: store.bookDirectory(for: book.bookId)).path)
    }

    func pauseDownload() {
        pauseMessage = "已暂停，点“继续下载”可接着传。"
        currentDownload?.cancel()
    }

    func syncBook(_ remote: RemoteBookDTO, serverString: String, store: BookLibraryStore) async {
        guard currentDownload == nil, !isLoadingList else { return }
        guard let base = normalizedBaseURL(serverString) else {
            downloadStatuses[remote.bookId] = .failed("请输入有效的 Mac 书库地址。")
            return
        }
        downloadingBookId = remote.bookId
        connectionError = nil
        downloadStatuses[remote.bookId] = .downloading(progress: nil, message: "正在同步目录…")
        pauseMessage = ""
        chapterBytes = [:]
        downloadedBytes = 0
        let token = UUID()
        downloadToken = token

        let app = UIApplication.shared
        let wasIdleTimerDisabled = app.isIdleTimerDisabled
        app.isIdleTimerDisabled = true
        backgroundTask = app.beginBackgroundTask(withName: "Mac 书库下载") { [weak self] in
            guard let self else { return }
            self.pauseMessage = "已保存下载进度。解锁后点“继续下载”即可接着传。"
            self.currentDownload?.cancel()
            self.endBackgroundTask()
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
        defer {
            downloadToken = nil
            store.reload()
        }
        do {
            guard !bookId.contains("/"), try Self.localFile(bookId, in: store.rootDirectory).path == bookDir.standardizedFileURL.path else {
                throw URLError(.badServerResponse)
            }
            try fm.createDirectory(at: bookDir, withIntermediateDirectories: true)
            try Data().write(to: marker, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])

            let books = try await fetchCatalog(base)
            guard let remote = books.first(where: { $0.bookId == bookId }) else {
                downloadStatuses[bookId] = .failed("Mac 上找不到这本书，请重新连接书库。")
                return
            }
            remoteBooks = books
            let manifestURL = bookDir.appendingPathComponent("book.json")
            let manifestData = try await Self.downloadData(from: Self.remoteFile(remote.bookJsonUrl, at: base), with: session)
            let manifest = try JSONDecoder().decode(BookManifest.self, from: manifestData)
            guard manifest.bookId == bookId else { throw URLError(.badServerResponse) }
            if !fm.fileExists(atPath: manifestURL.path) {
                try manifestData.write(to: manifestURL, options: .atomic)
            }

            if let coverPath = remote.coverUrl, let coverName = manifest.coverImage {
                let cover = try Self.localFile(coverName, in: bookDir)
                if !fm.fileExists(atPath: cover.path) {
                    let data = try await Self.downloadData(from: Self.remoteFile(coverPath, at: base), with: session)
                    try data.write(to: cover, options: .atomic)
                }
            }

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
            let total = downloads.reduce(Int64(0)) { sum, download in
                sum + (download.0.ready ? Int64(download.0.audioBytes) : 0)
            }
            downloadStatuses[bookId] = .downloading(progress: 0, message: "正在下载正文和插图…")
            let maxParallel = 3
            let session = self.session
            let reportProgress: @Sendable (String, Int64) -> Void = { [weak self] chapterId, bytes in
                Task { @MainActor in
                    self?.updateProgress(bytes, chapterId: chapterId, total: total, token: token)
                }
            }
            var chapters = downloads.makeIterator()
            try await withThrowingTaskGroup(of: Void.self) { group in
                var inFlight = 0
                var finished = 0
                while let (chapter, meta) = chapters.next() {
                    try Task.checkCancellation()
                    group.addTask {
                        let align = try Self.localFile(meta.alignmentFile, in: bookDir)
                        let alignment = try await Self.downloadData(from: Self.remoteFile(chapter.alignmentUrl, at: base), with: session)
                        let content = try JSONDecoder().decode(ChapterAlignment.self, from: alignment)
                        for file in content.imageFiles.sorted() {
                            guard ChapterAlignment.isImageFile(file) else { throw URLError(.badServerResponse) }
                            let image = try Self.localFile(file, in: bookDir)
                            if !FileManager.default.fileExists(atPath: image.path) {
                                let data = try await Self.downloadData(from: Self.remoteFile("books/\(bookId)/\(file)", at: base), with: session)
                                try FileManager.default.createDirectory(at: image.deletingLastPathComponent(), withIntermediateDirectories: true)
                                try data.write(to: image, options: .atomic)
                            }
                        }
                        if chapter.ready {
                            let audio = LANAudioDownload(
                                source: Self.remoteFile(chapter.audioUrl, at: base),
                                destination: try Self.localFile(meta.audioFile, in: bookDir),
                                byteCount: Int64(chapter.audioBytes), entityTag: chapter.audioETag
                            )
                            try await audio.fetch { bytes in reportProgress(meta.audioFile, bytes) }
                        }
                        try FileManager.default.createDirectory(at: align.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try alignment.write(to: align, options: .atomic)
                    }
                    inFlight += 1
                    if inFlight == maxParallel {
                        _ = try await group.next()
                        inFlight -= 1
                        finished += 1
                        updateReadingProgress(finished, chapterCount: downloads.count, audioBytes: total, bookId: bookId)
                    }
                }
                while let _ = try await group.next() {
                    finished += 1
                    updateReadingProgress(finished, chapterCount: downloads.count, audioBytes: total, bookId: bookId)
                }
            }
            try Task.checkCancellation()
            if let current = try? Data(contentsOf: manifestURL),
               let existing = try? JSONDecoder().decode(BookManifest.self, from: current),
               existing.voiceVersions?.isEmpty == false {
                var updated = manifest
                updated.preserveVoiceVersions(from: existing)
                try JSONEncoder().encode(updated).write(to: manifestURL, options: .atomic)
            } else {
                try manifestData.write(to: manifestURL, options: .atomic)
            }
            try fm.removeItem(at: marker)
            downloadStatuses[bookId] = .completed
        } catch {
            if Task.isCancelled {
                downloadStatuses[bookId] = .paused(pauseMessage)
            } else {
                downloadStatuses[bookId] = .failed("下载中断：\(error.localizedDescription)")
            }
        }
    }

    private func updateReadingProgress(_ completed: Int, chapterCount: Int, audioBytes: Int64, bookId: String) {
        guard audioBytes == 0 else { return }
        downloadStatuses[bookId] = .downloading(
            progress: Double(completed) / Double(chapterCount),
            message: "正在同步正文和插图（\(completed)/\(chapterCount) 章）"
        )
    }

    private func updateProgress(_ bytes: Int64, chapterId: String, total: Int64, token: UUID) {
        guard token == downloadToken, total > 0, let bookId = downloadingBookId else { return }
        let previous = chapterBytes.updateValue(bytes, forKey: chapterId) ?? 0
        downloadedBytes += bytes - previous
        downloadStatuses[bookId] = .downloading(
            progress: min(1, Double(downloadedBytes) / Double(total)),
            message: "已传输 \(TimeFormatter.fileSizeSummary(bytes: Int(downloadedBytes))) / \(TimeFormatter.fileSizeSummary(bytes: Int(total)))"
        )
    }

    private func pauseMarker(in bookDir: URL) -> URL {
        bookDir.appendingPathComponent(".lan-sync-in-progress")
    }

    private func fetchCatalog(_ base: URL) async throws -> [RemoteBookDTO] {
        let data = try await Self.downloadData(from: base.appendingPathComponent("api/books"), with: session)
        return try JSONDecoder().decode(RemoteBooksResponse.self, from: data).books
    }

    private nonisolated static func remoteFile(_ path: String, at base: URL) -> URL {
        base.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }

    private nonisolated static func localFile(_ path: String, in directory: URL) throws -> URL {
        guard !path.isEmpty, path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".."
        }) else { throw URLError(.badServerResponse) }
        return directory.appendingPathComponent(path).standardizedFileURL
    }

    private nonisolated static func downloadData(from url: URL, with session: URLSession) async throws -> Data {
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}
