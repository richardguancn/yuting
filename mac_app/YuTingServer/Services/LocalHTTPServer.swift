import Darwin
import Foundation
import Network
import UniformTypeIdentifiers

final class LocalHTTPServer: @unchecked Sendable {
    enum State: Equatable, Sendable {
        case stopped
        case starting
        case running(port: Int)
        case failed(String)
    }

    private struct RequestContext: Sendable {
        let connection: NWConnection
        let clientIP: String
        let method: String
        let path: String
        var isHead: Bool { method == "HEAD" }
    }

    var onStateChange: (@Sendable (State) -> Void)?
    var onRequestLog: (@Sendable (RequestLogEntry) -> Void)?

    private let queue = DispatchQueue(label: "com.gdy.yuting.server.http", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "com.gdy.yuting.server.http-io", qos: .userInitiated, attributes: .concurrent)
    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var audiobooksDir: URL

    init(audiobooksDir: URL) {
        self.audiobooksDir = audiobooksDir.resolvingSymlinksInPath().standardizedFileURL
    }

    func updateAudiobooksDir(_ url: URL) {
        queue.async {
            self.audiobooksDir = url.resolvingSymlinksInPath().standardizedFileURL
        }
    }

    func start(port: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopInternal()
            guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)), port > 0 && port <= 65535 else {
                self.notifyState(.failed(String(localized: "端口号无效：\(port)，请使用 1–65535")))
                return
            }

            self.notifyState(.starting)
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true

            do {
                let newListener = try NWListener(using: params, on: nwPort)
                self.listener = newListener

                newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                    guard let self, let newListener, self.listener === newListener else { return }
                    switch state {
                    case .ready:
                        self.notifyState(.running(port: port))
                    case .failed(let error):
                        self.notifyState(.failed(Self.describeListenerError(error, port: port)))
                        self.stopInternal()
                    case .cancelled:
                        break
                    case .waiting(let error):
                        // 无论 EADDRINUSE 还是 EACCES/其他绑定错误，均立即失败反馈而非永久停留在 .starting
                        self.notifyState(.failed(Self.describeListenerError(error, port: port)))
                        self.stopInternal()
                    default:
                        break
                    }
                }

                newListener.newConnectionHandler = { [weak self, weak newListener] conn in
                    guard let self, let newListener, self.listener === newListener else {
                        conn.cancel()
                        return
                    }
                    self.accept(conn)
                }

                newListener.start(queue: self.queue)
            } catch {
                self.notifyState(.failed(String(localized: "无法启动监听：\(error.localizedDescription)")))
            }
        }
    }

    func stop() {
        queue.async {
            self.stopInternal()
            self.notifyState(.stopped)
        }
    }

    private func stopInternal() {
        if let old = listener {
            old.stateUpdateHandler = nil
            old.newConnectionHandler = nil
            old.cancel()
            listener = nil
        }
        for (_, conn) in activeConnections {
            conn.cancel()
        }
        activeConnections.removeAll()
    }

    private func notifyState(_ state: State) {
        onStateChange?(state)
    }

    private static func describeListenerError(_ error: NWError, port: Int) -> String {
        if case .posix(let code) = error, code == .EADDRINUSE {
            return String(localized: "端口 \(port) 已被占用（可能终端仍在运行 uv run audiobook serve），请停止旧服务或更换端口。")
        }
        return String(localized: "服务监听失败：\(error.localizedDescription)")
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        activeConnections[id] = connection

        // 空闲/半开连接 15 秒超时，防止慢客户端或 preconnect 耗尽 FD
        let timeoutWork = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.activeConnections.removeValue(forKey: id)
            connection.cancel()
        }
        queue.asyncAfter(deadline: .now() + 15.0, execute: timeoutWork)

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                timeoutWork.cancel()
                self.activeConnections.removeValue(forKey: id)
            default:
                break
            }
        }

        connection.start(queue: queue)
        receiveRequestHeader(
            on: connection,
            buffer: Data(),
            scanner: HTTPHeaderScanner(maxHeaderBytes: 64 * 1024),
            timeoutWork: timeoutWork
        )
    }

    private func receiveRequestHeader(
        on connection: NWConnection,
        buffer: Data,
        scanner: HTTPHeaderScanner,
        timeoutWork: DispatchWorkItem
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                timeoutWork.cancel()
                connection.cancel()
                return
            }

            var nextBuffer = buffer
            var nextScanner = scanner
            if let data, !data.isEmpty {
                nextBuffer.append(data)
            }

            switch nextScanner.scan(buffer: nextBuffer) {
            case .headerTooLarge:
                timeoutWork.cancel()
                let ctx = RequestContext(connection: connection, clientIP: self.clientIP(of: connection), method: "GET", path: "/")
                self.sendJSONError(ctx, status: 431, reason: "Request Header Fields Too Large")
                return
            case .found(let headerEndIndex):
                timeoutWork.cancel()
                let sepEnd = max(0, headerEndIndex - HTTPHeaderScanner.delimiter.count)
                let headerData = nextBuffer.subdata(in: 0..<sepEnd)
                self.handleHTTPRequest(headerData: headerData, connection: connection)
                return
            case .incomplete:
                if isComplete {
                    timeoutWork.cancel()
                    connection.cancel()
                    return
                }
                self.receiveRequestHeader(on: connection, buffer: nextBuffer, scanner: nextScanner, timeoutWork: timeoutWork)
            }
        }
    }

    private func handleHTTPRequest(headerData: Data, connection: NWConnection) {
        let clientIP = clientIP(of: connection)
        guard case .success(let req) = HTTPRequestParser.parse(headerData: headerData) else {
            sendJSONError(RequestContext(connection: connection, clientIP: clientIP, method: "?", path: "/"), status: 400, reason: "Bad Request")
            return
        }

        let ctx = RequestContext(connection: connection, clientIP: clientIP, method: req.method, path: req.path)
        guard req.method == "GET" || req.method == "HEAD" else {
            sendJSONError(ctx, status: 405, reason: "Method Not Allowed")
            return
        }

        if req.path == "/" || req.path == "/health" {
            sendJSON(HealthResponse(ok: true, service: "YuTing Library Server"), status: 200, ctx: ctx)
            return
        }

        let rootDir = audiobooksDir
        if req.path == "/api/books" {
            // 将全书库扫描与 JSON 编码移至并发 I/O 队列，不阻塞 NWListener 串行收包队列
            ioQueue.async { [weak self] in
                guard let self else { return }
                let books = BookScanner.scanForAPI(audiobooksDir: rootDir)
                self.sendJSON(RemoteBooksResponse(books: books), status: 200, ctx: ctx)
            }
            return
        }

        if req.path.hasPrefix("/books/") {
            let rel = String(req.path.dropFirst("/books/".count))
            ioQueue.async { [weak self] in
                self?.serveBookFile(relativePath: rel, headers: req.headers, rootDir: rootDir, ctx: ctx)
            }
            return
        }

        sendJSONError(ctx, status: 404, reason: "Not found")
    }

    private func serveBookFile(
        relativePath: String,
        headers: [String: String],
        rootDir: URL,
        ctx: RequestContext
    ) {
        guard YuTingPathSafety.isAllowedPublicBookSubpath(relativePath) else {
            let status = YuTingPathSafety.isSafeRelativePath(relativePath) ? 404 : 403
            sendJSONError(ctx, status: status, reason: status == 403 ? "Forbidden" : "Not found")
            return
        }

        let target = rootDir.appendingPathComponent(relativePath)
        guard YuTingPathSafety.isDescendant(target, ofRoot: rootDir) else {
            sendJSONError(ctx, status: 403, reason: "Forbidden")
            return
        }

        guard let handle = try? FileHandle(forReadingFrom: target) else {
            sendJSONError(ctx, status: 404, reason: "Not found")
            return
        }

        var shouldCloseHandle = true
        defer {
            if shouldCloseHandle {
                try? handle.close()
            }
        }

        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            sendJSONError(ctx, status: 404, reason: "Not found")
            return
        }

        let fileSize = info.st_size
        let tag = "\"\(info.st_dev)-\(info.st_ino)-\(info.st_size)-\(info.st_mtimespec.tv_sec)-\(info.st_mtimespec.tv_nsec)-\(info.st_ctimespec.tv_sec)-\(info.st_ctimespec.tv_nsec)\""
        let contentType = Self.mimeType(for: target)

        let ifRangeOK = HTTPByteRangeParser.matchesIfRange(headers["if-range"], currentStrongETag: tag)
        let rangeResult = ifRangeOK
            ? HTTPByteRangeParser.parse(header: headers["range"], fileSize: fileSize)
            : .none

        switch rangeResult {
        case .unsatisfiable:
            sendRangeNotSatisfiable(fileSize: fileSize, ctx: ctx)
            return

        case .single(let start, let end):
            let length = end - start + 1
            let header = Self.buildHTTPHeader(
                status: 206,
                reason: "Partial Content",
                headers: [
                    ("Content-Type", contentType),
                    ("Accept-Ranges", "bytes"),
                    ("ETag", tag),
                    ("Content-Range", "bytes \(start)-\(end)/\(fileSize)"),
                    ("Content-Length", "\(length)"),
                    ("Connection", "close"),
                ]
            )
            shouldCloseHandle = false
            streamFile(handle: handle, headerData: header, offset: UInt64(start), length: length, statusCode: 206, ctx: ctx)

        case .none, .multiple:
            let header = Self.buildHTTPHeader(
                status: 200,
                reason: "OK",
                headers: [
                    ("Content-Type", contentType),
                    ("Accept-Ranges", "bytes"),
                    ("ETag", tag),
                    ("Content-Length", "\(fileSize)"),
                    ("Connection", "close"),
                ]
            )
            shouldCloseHandle = false
            streamFile(handle: handle, headerData: header, offset: 0, length: fileSize, statusCode: 200, ctx: ctx)
        }
    }

    private func streamFile(
        handle: FileHandle,
        headerData: Data,
        offset: UInt64,
        length: Int64,
        statusCode: Int,
        ctx: RequestContext
    ) {
        if ctx.isHead || length == 0 {
            try? handle.close()
            ctx.connection.send(content: headerData, isComplete: true, completion: .contentProcessed { _ in
                ctx.connection.cancel()
            })
            logRequest(ctx, status: statusCode, bytes: 0)
            return
        }

        do {
            try handle.seek(toOffset: offset)
        } catch {
            try? handle.close()
            sendJSONError(ctx, status: 500, reason: "Read error")
            return
        }

        ctx.connection.send(content: headerData, completion: .contentProcessed { [weak self] error in
            guard let self else {
                try? handle.close()
                return
            }
            if error != nil {
                try? handle.close()
                ctx.connection.cancel()
                return
            }
            self.ioQueue.async {
                self.sendNextChunk(handle: handle, remaining: length, totalPlanned: Int(length), statusCode: statusCode, ctx: ctx)
            }
        })
    }

    private func sendNextChunk(
        handle: FileHandle,
        remaining: Int64,
        totalPlanned: Int,
        statusCode: Int,
        ctx: RequestContext
    ) {
        let toRead = Int(min(512 * 1024, remaining))
        let chunk: Data?
        do {
            chunk = try handle.read(upToCount: toRead)
        } catch {
            try? handle.close()
            ctx.connection.cancel()
            return
        }

        guard let data = chunk, !data.isEmpty else {
            try? handle.close()
            ctx.connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                ctx.connection.cancel()
            })
            logRequest(ctx, status: statusCode, bytes: totalPlanned - Int(remaining))
            return
        }

        let nextRemaining = remaining - Int64(data.count)
        let isLast = (nextRemaining <= 0)
        ctx.connection.send(content: data, isComplete: isLast, completion: .contentProcessed { [weak self] error in
            guard let self else {
                try? handle.close()
                return
            }
            if error != nil {
                try? handle.close()
                ctx.connection.cancel()
                return
            }
            if isLast {
                try? handle.close()
                ctx.connection.cancel()
                self.logRequest(ctx, status: statusCode, bytes: totalPlanned)
            } else {
                self.ioQueue.async {
                    self.sendNextChunk(handle: handle, remaining: nextRemaining, totalPlanned: totalPlanned, statusCode: statusCode, ctx: ctx)
                }
            }
        })
    }

    private func sendRangeNotSatisfiable(fileSize: Int64, ctx: RequestContext) {
        let header = Self.buildHTTPHeader(
            status: 416,
            reason: "Requested Range Not Satisfiable",
            headers: [
                ("Content-Range", "bytes */\(fileSize)"),
                ("Content-Length", "0"),
                ("Connection", "close"),
            ]
        )
        ctx.connection.send(content: header, isComplete: true, completion: .contentProcessed { _ in
            ctx.connection.cancel()
        })
        logRequest(ctx, status: 416, bytes: 0)
    }

    private func sendJSON<T: Encodable>(_ payload: T, status: Int, ctx: RequestContext) {
        let body = (try? JSONEncoder().encode(payload)) ?? Data("{}".utf8)
        let header = Self.buildHTTPHeader(
            status: status,
            reason: Self.reasonPhrase(for: status),
            headers: [
                ("Content-Type", "application/json; charset=utf-8"),
                ("Content-Length", "\(body.count)"),
                ("Cache-Control", "no-cache"),
                ("Connection", "close"),
            ]
        )
        var packet = header
        let bodyToSend = HTTPResponseHeadGuard.bodyToSend(isHead: ctx.isHead, body: body)
        if !bodyToSend.isEmpty {
            packet.append(bodyToSend)
        }
        ctx.connection.send(content: packet, isComplete: true, completion: .contentProcessed { _ in
            ctx.connection.cancel()
        })
        logRequest(ctx, status: status, bytes: bodyToSend.count)
    }

    private func sendJSONError(_ ctx: RequestContext, status: Int, reason: String) {
        sendJSON(["error": reason], status: status, ctx: ctx)
    }

    private func logRequest(_ ctx: RequestContext, status: Int, bytes: Int) {
        onRequestLog?(RequestLogEntry(
            timestamp: Date(),
            clientIP: ctx.clientIP,
            method: ctx.method,
            path: ctx.path,
            statusCode: status,
            responseBytes: bytes
        ))
    }

    private func clientIP(of connection: NWConnection) -> String {
        if case .hostPort(let host, _) = connection.endpoint {
            var s = "\(host)"
            if s.hasPrefix("::ffff:") {
                s = String(s.dropFirst("::ffff:".count))
            }
            if let pct = s.firstIndex(of: "%") {
                s = String(s[..<pct])
            }
            return s
        }
        return "unknown"
    }

    private static func buildHTTPHeader(status: Int, reason: String, headers: [(String, String)]) -> Data {
        var text = "HTTP/1.1 \(status) \(reason)\r\n"
        for (k, v) in headers {
            text += "\(k): \(v)\r\n"
        }
        text += "\r\n"
        return Data(text.utf8)
    }

    private static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 416: return "Requested Range Not Satisfiable"
        case 431: return "Request Header Fields Too Large"
        default: return "Internal Server Error"
        }
    }

    private static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "m4a": return "audio/mp4"
        case "json": return "application/json; charset=utf-8"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "html", "htm": return "text/html; charset=utf-8"
        case "wav": return "audio/wav"
        default:
            if let ut = UTType(filenameExtension: url.pathExtension),
               let mime = ut.preferredMIMEType {
                return mime
            }
            return "application/octet-stream"
        }
    }
}
