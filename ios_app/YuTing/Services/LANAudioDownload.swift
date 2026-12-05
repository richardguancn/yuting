import Darwin
import Foundation

struct LANAudioDownload: Sendable {
    let source: URL
    let destination: URL
    let byteCount: Int64
    let entityTag: String?

    private struct Version: Codable, Equatable {
        let source: URL
        let tag: String
    }

    private var partial: URL { sidecar(".part") }
    private var partialVersion: URL { sidecar(".part.json") }
    private var installedVersion: URL { sidecar(".lan.json") }

    private func sidecar(_ suffix: String) -> URL {
        destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent)\(suffix)")
    }

    private func size(of url: URL) -> Int64 {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
    }

    private func readVersion(_ url: URL) -> Version? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Version.self, from: data)
    }

    private func saveVersion(_ tag: String?, at url: URL) throws {
        if let tag {
            let data = try JSONEncoder().encode(Version(source: source, tag: tag))
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } else if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    func fetch(progress: @escaping @Sendable (Int64) -> Void) async throws {
        let fm = FileManager.default
        let installed = readVersion(installedVersion)
        let expected = entityTag.map { Version(source: source, tag: $0) }
        if size(of: destination) == byteCount,
           expected == nil ? (installed == nil || installed?.source == source) : installed == expected {
            progress(byteCount)
            return
        }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

        for attempt in 0..<3 {
            try Task.checkCancellation()
            do {
                let checkpoint = readVersion(partialVersion)
                let offset = expected != nil && checkpoint == expected
                    ? max(0, size(of: partial)) : 0
                let tag: String?
                if offset == byteCount, let expected {
                    tag = expected.tag
                } else {
                    let resumeOffset = offset < byteCount ? offset : 0
                    progress(resumeOffset)
                    var request = URLRequest(url: source)
                    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                    if resumeOffset > 0 {
                        request.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range")
                        request.setValue(checkpoint?.tag, forHTTPHeaderField: "If-Range")
                    }
                    let transfer = AudioFileTransfer(
                        byteCount: byteCount, offset: resumeOffset, expectedTag: entityTag,
                        resumeTag: checkpoint?.tag, progress: progress
                    ) { responseTag, append in
                        if !append {
                            let fm = FileManager.default
                            if fm.fileExists(atPath: partial.path) { try fm.removeItem(at: partial) }
                            try Data().write(to: partial, options: .completeFileProtectionUntilFirstUserAuthentication)
                            try saveVersion(responseTag, at: partialVersion)
                        }
                        return try FileHandle(forWritingTo: partial)
                    }
                    tag = try await transfer.receive(request)
                }
                try Task.checkCancellation()
                guard size(of: partial) == byteCount else { throw URLError(.networkConnectionLost) }
                try saveVersion(nil, at: installedVersion)
                guard rename(partial.path, destination.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                try saveVersion(tag, at: installedVersion)
                try saveVersion(nil, at: partialVersion)
                progress(byteCount)
                return
            } catch let error as URLError where attempt < 2 && Self.isTransient(error.code) {
                try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_000_000_000)
            }
        }
    }

    private static func isTransient(_ code: URLError.Code) -> Bool {
        [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost].contains(code)
    }
}

private final class AudioFileTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let byteCount: Int64
    private let offset: Int64
    private let expectedTag: String?
    private let resumeTag: String?
    private let progress: @Sendable (Int64) -> Void
    private let openFile: @Sendable (String?, Bool) throws -> FileHandle

    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var completion: CheckedContinuation<String?, Error>?

    // URLSession invokes these callbacks serially on its delegate queue.
    private var file: FileHandle?
    private var received: Int64 = 0
    private var tag: String?
    private var failure: Error?
    private var lastProgress: TimeInterval = 0

    init(byteCount: Int64, offset: Int64, expectedTag: String?, resumeTag: String?,
         progress: @escaping @Sendable (Int64) -> Void,
         openFile: @escaping @Sendable (String?, Bool) throws -> FileHandle) {
        self.byteCount = byteCount
        self.offset = offset
        self.expectedTag = expectedTag
        self.resumeTag = resumeTag
        self.progress = progress
        self.openFile = openFile
    }

    func receive(_ request: URLRequest) async throws -> String? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                defer { lock.unlock() }
                guard !cancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 25
                config.timeoutIntervalForResource = 3600
                config.allowsCellularAccess = false
                let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
                let task = session.dataTask(with: request)
                self.completion = continuation
                self.task = task
                task.resume()
            }
        } onCancel: {
            self.lock.lock()
            self.cancelled = true
            let task = self.task
            self.lock.unlock()
            task?.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            let responseTag = http.value(forHTTPHeaderField: "ETag").flatMap { value in
                value.hasPrefix("\"") && value.hasSuffix("\"") ? value : nil
            }
            let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity"
            let append = http.statusCode == 206 && offset > 0
            guard encoding == "identity", expectedTag == nil || expectedTag == responseTag else {
                throw URLError(.badServerResponse)
            }
            if append {
                guard responseTag != nil, responseTag == resumeTag,
                      http.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(byteCount - 1)/\(byteCount)",
                      response.expectedContentLength == byteCount - offset else {
                    throw URLError(.badServerResponse)
                }
                received = offset
            } else {
                guard http.statusCode == 200, response.expectedContentLength == byteCount else {
                    throw URLError(.badServerResponse)
                }
            }
            tag = responseTag
            let output = try openFile(responseTag, append)
            file = output
            guard try output.seekToEnd() == UInt64(received) else { throw URLError(.cannotWriteToFile) }
            progress(received)
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let file, failure == nil else { return }
        do {
            guard Int64(data.count) <= byteCount - received else { throw URLError(.badServerResponse) }
            try file.write(contentsOf: data)
            received += Int64(data.count)
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastProgress >= 0.25 {
                lastProgress = now
                progress(received)
            }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { session.finishTasksAndInvalidate() }
        do { try file?.close() } catch { failure = failure ?? error }
        file = nil
        lock.lock()
        let continuation = completion
        completion = nil
        self.task = nil
        let wasCancelled = cancelled
        lock.unlock()
        if wasCancelled {
            continuation?.resume(throwing: CancellationError())
        } else if let failure = failure ?? error {
            continuation?.resume(throwing: failure)
        } else if received != byteCount || byteCount <= 0 {
            continuation?.resume(throwing: URLError(.networkConnectionLost))
        } else {
            continuation?.resume(returning: tag)
        }
    }
}
