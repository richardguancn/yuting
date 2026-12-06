import Foundation

/// 统一 HTTP 请求头线性扫描、请求行解析、Byte Range 解析与 ETag 校验。
public enum HTTPHeaderScanResult: Equatable, Sendable {
    case incomplete
    case found(headerEndIndex: Int) // `\r\n\r\n` 后的首个字节下标
    case headerTooLarge
}

public struct HTTPHeaderScanner: Sendable {
    public static let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // "\r\n\r\n"
    public let maxHeaderBytes: Int
    private(set) var scannedOffset: Int = 0

    public init(maxHeaderBytes: Int = 64 * 1024) {
        self.maxHeaderBytes = maxHeaderBytes
    }

    /// O(N) 增量查找 `\r\n\r\n`，避免每个分片到达都从下标 0 全量重扫。
    public mutating func scan(buffer: Data) -> HTTPHeaderScanResult {
        if buffer.count > maxHeaderBytes {
            // 若在限制前已经完整到达 header，依然可继续解析；否则判超限。
            let searchLimit = min(buffer.count, maxHeaderBytes)
            let start = max(0, scannedOffset - 3)
            if start < searchLimit,
               let range = buffer.range(of: Self.delimiter, in: start..<searchLimit) {
                return .found(headerEndIndex: range.upperBound)
            }
            return .headerTooLarge
        }
        let start = max(0, scannedOffset - 3)
        if start < buffer.count,
           let range = buffer.range(of: Self.delimiter, in: start..<buffer.count) {
            return .found(headerEndIndex: range.upperBound)
        }
        scannedOffset = buffer.count
        return .incomplete
    }
}

public struct ParsedHTTPRequest: Equatable, Sendable {
    public let method: String
    public let rawTarget: String
    public let path: String
    public let query: String?
    public let headers: [String: String]

    public var isHead: Bool { method == "HEAD" }
}

public enum HTTPRequestParseError: Error, Equatable, Sendable {
    case invalidEncoding
    case emptyRequestLine
    case malformedRequestLine
    case unsupportedVersion
}

public enum HTTPRequestParser {
    public static func parse(headerData: Data) -> Result<ParsedHTTPRequest, HTTPRequestParseError> {
        guard let raw = String(data: headerData, encoding: .utf8) else {
            return .failure(.invalidEncoding)
        }
        let lines = raw.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .failure(.emptyRequestLine)
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            return .failure(.malformedRequestLine)
        }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let version = String(parts[2])
        guard version.hasPrefix("HTTP/1."), !rawTarget.isEmpty else {
            return .failure(.unsupportedVersion)
        }
        for scalar in rawTarget.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
            return .failure(.malformedRequestLine)
        }

        let pathPart: String
        let queryPart: String?
        if let qIdx = rawTarget.firstIndex(of: "?") {
            pathPart = String(rawTarget[..<qIdx])
            queryPart = String(rawTarget[rawTarget.index(after: qIdx)...])
        } else {
            pathPart = rawTarget
            queryPart = nil
        }
        guard let decodedPath = pathPart.removingPercentEncoding else {
            return .failure(.malformedRequestLine)
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }

        return .success(ParsedHTTPRequest(
            method: method,
            rawTarget: rawTarget,
            path: decodedPath,
            query: queryPart,
            headers: headers
        ))
    }
}

public enum HTTPByteRangeResult: Equatable, Sendable {
    case none
    case single(start: Int64, end: Int64)
    case multiple // RFC 9110: 多段 Range 若不返回 multipart，服务端应安全回退 200 OK 全量响应
    case unsatisfiable
}

public enum HTTPByteRangeParser {
    /// 依据 RFC 9110 §14.1.2 解析 `Range` 请求头。
    public static func parse(header: String?, fileSize: Int64) -> HTTPByteRangeResult {
        guard let rawHeader = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHeader.isEmpty else {
            return .none
        }
        guard rawHeader.lowercased().hasPrefix("bytes=") else {
            return .none
        }
        guard fileSize > 0 else {
            return .unsatisfiable
        }

        let spec = String(rawHeader.dropFirst("bytes=".count)).trimmingCharacters(in: .whitespaces)
        guard !spec.isEmpty else { return .unsatisfiable }
        if spec.contains(",") {
            // 校验每个子段语法合法性，避免伪造垃圾逗号触发 200；合法多段返回 .multiple
            let parts = spec.split(separator: ",", omittingEmptySubsequences: false)
            for part in parts {
                let p = part.trimmingCharacters(in: .whitespaces)
                guard p.contains("-") else { return .unsatisfiable }
            }
            return .multiple
        }

        let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2 else { return .unsatisfiable }
        let startStr = bounds[0].trimmingCharacters(in: .whitespaces)
        let endStr = bounds[1].trimmingCharacters(in: .whitespaces)

        if startStr.isEmpty {
            // 后缀范围: bytes=-N
            guard let suffixLen = Int64(endStr), suffixLen > 0 else {
                return .unsatisfiable
            }
            let start = max(0, fileSize - suffixLen)
            return .single(start: start, end: fileSize - 1)
        }

        guard let start = Int64(startStr), start >= 0, start < fileSize else {
            return .unsatisfiable
        }
        if endStr.isEmpty {
            return .single(start: start, end: fileSize - 1)
        }
        guard let rawEnd = Int64(endStr), rawEnd >= start else {
            return .unsatisfiable
        }
        return .single(start: start, end: min(rawEnd, fileSize - 1))
    }

    /// 规范提取强/弱 ETag（如 `"abc"` 或 `W/"abc"` -> `abc`），用于客户端校验。
    public static func extractETagToken(_ rawHeader: String?) -> String? {
        guard var trimmed = rawHeader?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed.hasPrefix("W/") || trimmed.hasPrefix("w/") {
            trimmed = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }
        guard trimmed.hasPrefix("\""), trimmed.hasSuffix("\""), trimmed.count >= 2 else {
            return nil
        }
        return String(trimmed.dropFirst().dropLast())
    }

    /// RFC 9110 §13.1.5: `If-Range` 必须采用强比较（不匹配弱 ETag，且若不匹配应回退 200）。
    public static func matchesIfRange(_ ifRangeHeader: String?, currentStrongETag: String) -> Bool {
        guard let trimmed = ifRangeHeader?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return true
        }
        if trimmed.hasPrefix("W/") || trimmed.hasPrefix("w/") {
            return false
        }
        guard let reqToken = extractETagToken(trimmed) else { return false }
        let curToken = extractETagToken(currentStrongETag) ?? currentStrongETag
        return reqToken == curToken
    }
}

/// 强制 HEAD 请求不返回消息体字节。
public enum HTTPResponseHeadGuard {
    public static func bodyToSend(isHead: Bool, body: Data) -> Data {
        isHead ? Data() : body
    }
}
