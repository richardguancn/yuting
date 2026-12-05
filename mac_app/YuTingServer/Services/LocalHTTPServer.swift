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

    var onStateChange: (@Sendable (State) -> Void)?
    var onRequestLog: (@Sendable (RequestLogEntry) -> Void)?

    private let queue = DispatchQueue(label: "com.gdy.yuting.server.http", qos: .userInitiated)
    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var audiobooksDir: URL
    private var currentPort: Int = 8765

    static func fileVersion(at url: URL) -> (size: Int, tag: String)? {
        var info = stat()
        guard stat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return (Int(info.st_size), entityTag(info))
    }

    private static func entityTag(_ info: stat) -> String {
        "\"\(info.st_dev)-\(info.st_ino)-\(info.st_size)-\(info.st_mtimespec.tv_sec)-\(info.st_mtimespec.tv_nsec)-\(info.st_ctimespec.tv_sec)-\(info.st_ctimespec.tv_nsec)\""
    }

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
            self.currentPort = port
            guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)), port > 0 && port <= 65535 else {
                self.notifyState(.failed("端口号无效：\(port)，请使用 1–65535"))
                return
            }

            self.notifyState(.starting)
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true

            do {
                let newListener = try NWListener(using: params, on: nwPort)
                self.listener = newListener

                newListener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.notifyState(.running(port: port))
                    case .failed(let error):
                        self.notifyState(.failed(Self.describeListenerError(error, port: port)))
                        self.stopInternal()
                    case .cancelled:
                        break
                    case .waiting(let error):
                        if case .posix(let code) = error, code == .EADDRINUSE {
                            self.notifyState(.failed(Self.describeListenerError(error, port: port)))
                            self.stopInternal()
                        }
                    default:
                        break
                    }
                }

                newListener.newConnectionHandler = { [weak self] conn in
                    self?.accept(conn)
                }

                newListener.start(queue: self.queue)
            } catch {
                self.notifyState(.failed("无法启动监听：\(error.localizedDescription)"))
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
        listener?.cancel()
        listener = nil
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
            return "端口 \(port) 已被占用（可能终端仍在运行 uv run audiobook serve），请停止旧服务或更换端口。"
        }
        return "服务监听失败：\(error.localizedDescription)"
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        activeConnections[id] = connection

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                self.activeConnections.removeValue(forKey: id)
            default:
                break
            }
        }

        connection.start(queue: queue)
        receiveRequestHeader(on: connection, buffer: Data())
    }

    private func receiveRequestHeader(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                connection.cancel()
                return
            }

            var nextBuffer = buffer
            if let data, !data.isEmpty {
                nextBuffer.append(data)
            }

            if nextBuffer.count > 65536 {
                self.sendJSONError(on: connection, status: 431, reason: "Request Header Fields Too Large", clientIP: self.clientIP(of: connection), method: "GET", path: "/")
                return
            }

            let separator = Data("\r\n\r\n".utf8)
            if let range = nextBuffer.range(of: separator) {
                let headerData = nextBuffer.subdata(in: 0..<range.lowerBound)
                self.handleHTTPRequest(headerData: headerData, connection: connection)
                return
            }

            if isComplete {
                connection.cancel()
                return
            }

            self.receiveRequestHeader(on: connection, buffer: nextBuffer)
        }
    }

    private func handleHTTPRequest(headerData: Data, connection: NWConnection) {
        let clientIP = clientIP(of: connection)
        guard let raw = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
            sendJSONError(on: connection, status: 400, reason: "Bad Request", clientIP: clientIP, method: "?", path: "/")
            return
        }

        let lines = raw.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendJSONError(on: connection, status: 400, reason: "Bad Request", clientIP: clientIP, method: "?", path: "/")
            return
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            sendJSONError(on: connection, status: 400, reason: "Bad Request", clientIP: clientIP, method: "?", path: "/")
            return
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let rawPath = rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? "/"
        let path = rawPath.removingPercentEncoding ?? rawPath

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = val
            }
        }

        guard method == "GET" || method == "HEAD" else {
            sendJSONError(on: connection, status: 405, reason: "Method Not Allowed", clientIP: clientIP, method: method, path: path)
            return
        }

        let isHead = (method == "HEAD")

        if path == "/" || path == "/health" {
            let payload = HealthResponse(ok: true, service: "YuTing Library Server")
            sendJSON(payload, status: 200, isHead: isHead, on: connection, clientIP: clientIP, method: method, path: path)
            return
        }

        if path == "/api/books" {
            let books = BookScanner.scanForAPI(audiobooksDir: audiobooksDir)
            let payload = RemoteBooksResponse(books: books)
            sendJSON(payload, status: 200, isHead: isHead, on: connection, clientIP: clientIP, method: method, path: path)
            return
        }

        if path.hasPrefix("/books/") {
            let rel = String(path.dropFirst("/books/".count))
            serveBookFile(relativePath: rel, headers: headers, isHead: isHead, on: connection, clientIP: clientIP, method: method, path: path)
            return
        }

        sendJSONError(on: connection, status: 404, reason: "Not found", clientIP: clientIP, method: method, path: path)
    }

    private func serveBookFile(
        relativePath: String,
        headers: [String: String],
        isHead: Bool,
        on connection: NWConnection,
        clientIP: String,
        method: String,
        path: String
    ) {
        let root = audiobooksDir.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let target = root.appendingPathComponent(relativePath).resolvingSymlinksInPath().standardizedFileURL

        guard target.path.hasPrefix(rootPath) else {
            sendJSONError(on: connection, status: 403, reason: "Forbidden", clientIP: clientIP, method: method, path: path)
            return
        }

        guard Self.fileVersion(at: target) != nil, let handle = try? FileHandle(forReadingFrom: target) else {
            sendJSONError(on: connection, status: 404, reason: "Not found", clientIP: clientIP, method: method, path: path)
            return
        }

        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            sendJSONError(on: connection, status: 404, reason: "Not found", clientIP: clientIP, method: method, path: path)
            return
        }
        let fileSize = info.st_size
        let tag = Self.entityTag(info)
        let contentType = Self.mimeType(for: target)

        if let rangeHeader = headers["range"], rangeHeader.lowercased().hasPrefix("bytes="),
           headers["if-range"] == nil || headers["if-range"] == tag {
            let spec = String(rangeHeader.dropFirst("bytes=".count))
                .trimmingCharacters(in: .whitespaces)
                .split(separator: ",", maxSplits: 1)
                .first
                .map(String.init) ?? ""

            let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard bounds.count == 2 else {
                sendRangeNotSatisfiable(fileSize: fileSize, on: connection, clientIP: clientIP, method: method, path: path)
                return
            }

            let startStr = bounds[0]
            let endStr = bounds[1]
            let start: Int64
            let end: Int64

            if startStr.isEmpty {
                guard let suffix = Int64(endStr), suffix > 0 else {
                    sendRangeNotSatisfiable(fileSize: fileSize, on: connection, clientIP: clientIP, method: method, path: path)
                    return
                }
                start = max(0, fileSize - suffix)
                end = fileSize - 1
            } else {
                guard let parsedStart = Int64(startStr) else {
                    sendRangeNotSatisfiable(fileSize: fileSize, on: connection, clientIP: clientIP, method: method, path: path)
                    return
                }
                start = parsedStart
                if endStr.isEmpty {
                    end = fileSize - 1
                } else {
                    guard let parsedEnd = Int64(endStr) else {
                        sendRangeNotSatisfiable(fileSize: fileSize, on: connection, clientIP: clientIP, method: method, path: path)
                        return
                    }
                    end = min(parsedEnd, fileSize - 1)
                }
            }

            if fileSize == 0 || start < 0 || start >= fileSize || end < start {
                sendRangeNotSatisfiable(fileSize: fileSize, on: connection, clientIP: clientIP, method: method, path: path)
                return
            }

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
            streamFile(
                handle: handle,
                headerData: header,
                offset: UInt64(start),
                length: length,
                isHead: isHead,
                statusCode: 206,
                on: connection,
                clientIP: clientIP,
                method: method,
                path: path
            )
            return
        }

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
        streamFile(
            handle: handle,
            headerData: header,
            offset: 0,
            length: fileSize,
            isHead: isHead,
            statusCode: 200,
            on: connection,
            clientIP: clientIP,
            method: method,
            path: path
        )
    }

    private func streamFile(
        handle: FileHandle,
        headerData: Data,
        offset: UInt64,
        length: Int64,
        isHead: Bool,
        statusCode: Int,
        on connection: NWConnection,
        clientIP: String,
        method: String,
        path: String
    ) {
        if isHead || length == 0 {
            try? handle.close()
            connection.send(content: headerData, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            logRequest(clientIP: clientIP, method: method, path: path, status: statusCode, bytes: 0)
            return
        }

        do {
            try handle.seek(toOffset: offset)
        } catch {
            try? handle.close()
            sendJSONError(on: connection, status: 500, reason: "Read error", clientIP: clientIP, method: method, path: path)
            return
        }

        connection.send(content: headerData, completion: .contentProcessed { [weak self] error in
            guard let self else {
                try? handle.close()
                return
            }
            if error != nil {
                try? handle.close()
                connection.cancel()
                return
            }
            self.sendNextChunk(
                handle: handle,
                remaining: length,
                totalSent: Int(length),
                statusCode: statusCode,
                on: connection,
                clientIP: clientIP,
                method: method,
                path: path
            )
        })
    }

    private func sendNextChunk(
        handle: FileHandle,
        remaining: Int64,
        totalSent: Int,
        statusCode: Int,
        on connection: NWConnection,
        clientIP: String,
        method: String,
        path: String
    ) {
        if remaining <= 0 {
            try? handle.close()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            logRequest(clientIP: clientIP, method: method, path: path, status: statusCode, bytes: totalSent)
            return
        }

        let toRead = Int(min(512 * 1024, remaining))
        let chunk: Data?
        do {
            chunk = try handle.read(upToCount: toRead)
        } catch {
            try? handle.close()
            connection.cancel()
            return
        }

        guard let data = chunk, !data.isEmpty else {
            try? handle.close()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            logRequest(clientIP: clientIP, method: method, path: path, status: statusCode, bytes: totalSent - Int(remaining))
            return
        }

        let nextRemaining = remaining - Int64(data.count)
        let isLast = (nextRemaining <= 0)
        connection.send(content: data, isComplete: isLast, completion: .contentProcessed { [weak self] error in
            guard let self else {
                try? handle.close()
                return
            }
            if error != nil {
                try? handle.close()
                connection.cancel()
                return
            }
            if isLast {
                try? handle.close()
                connection.cancel()
                self.logRequest(clientIP: clientIP, method: method, path: path, status: statusCode, bytes: totalSent)
            } else {
                self.sendNextChunk(
                    handle: handle,
                    remaining: nextRemaining,
                    totalSent: totalSent,
                    statusCode: statusCode,
                    on: connection,
                    clientIP: clientIP,
                    method: method,
                    path: path
                )
            }
        })
    }

    private func sendRangeNotSatisfiable(
        fileSize: Int64,
        on connection: NWConnection,
        clientIP: String,
        method: String,
        path: String
    ) {
        let header = Self.buildHTTPHeader(
            status: 416,
            reason: "Requested Range Not Satisfiable",
            headers: [
                ("Content-Range", "bytes */\(fileSize)"),
                ("Content-Length", "0"),
                ("Connection", "close"),
            ]
        )
        connection.send(content: header, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
        logRequest(clientIP: clientIP, method: method, path: path, status: 416, bytes: 0)
    }

    private func sendJSON<T: Encodable>(
        _ payload: T,
        status: Int,
        isHead: Bool = false,
        on connection: NWConnection,
        clientIP: String,
        method: String,
        path: String
    ) {
        let encoder = JSONEncoder()
        let body = (try? encoder.encode(payload)) ?? Data("{}".utf8)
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
        if !isHead {
            packet.append(body)
        }
        connection.send(content: packet, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
        logRequest(clientIP: clientIP, method: method, path: path, status: status, bytes: isHead ? 0 : body.count)
    }

    private func sendJSONError(
        on connection: NWConnection,
        status: Int,
        reason: String,
        clientIP: String,
        method: String,
        path: String
    ) {
        sendJSON(["error": reason], status: status, isHead: false, on: connection, clientIP: clientIP, method: method, path: path)
    }

    private func logRequest(clientIP: String, method: String, path: String, status: Int, bytes: Int) {
        let entry = RequestLogEntry(
            timestamp: Date(),
            clientIP: clientIP,
            method: method,
            path: path,
            statusCode: status,
            responseBytes: bytes
        )
        onRequestLog?(entry)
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
