import Foundation

/// 统一的路径与标识安全校验、规范化及单次 URL 编码工具。
/// 保证在 Mac 服务端、iOS 本地导入、P2P 接收与局域网下载之间具备一致的安全边界。
public enum YuTingPathSafety {
    /// 校验 bookId 是否为单一安全目录名：仅允许字母数字开头，后接字母数字或 `._-`，禁止 `..`、斜杠、空串与隐藏名前缀。
    public static func isValidBookId(_ bookId: String) -> Bool {
        guard !bookId.isEmpty, bookId.utf8.count <= 128 else { return false }
        guard bookId != ".", bookId != ".." else { return false }
        var isFirst = true
        for scalar in bookId.unicodeScalars {
            let v = scalar.value
            let isAlnum = (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
            if isFirst {
                if !isAlnum { return false }
                isFirst = false
            } else {
                let allowedExtra = v == 46 || v == 95 || v == 45 // . _ -
                if !isAlnum && !allowedExtra { return false }
            }
        }
        return !bookId.contains("..")
    }

    /// 校验相对路径安全：禁止空路径、前导斜杠、反斜杠、空路径段 (`//`)、`.`、`..` 及 ASCII 控制字符。
    public static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\") else { return false }
        if path.hasSuffix("/") { return false }
        for scalar in path.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
            return false
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty else { return false }
        for seg in segments {
            if seg.isEmpty || seg == "." || seg == ".." {
                return false
            }
        }
        return true
    }

    /// Mac HTTP 静态文件暴露白名单过滤：在安全相对路径之上禁止访问内部缓存、声线与隐藏目录。
    public static func isAllowedPublicBookSubpath(_ relativePath: String) -> Bool {
        guard isSafeRelativePath(relativePath) else { return false }
        let segments = relativePath.split(separator: "/")
        guard let first = segments.first else { return false }
        if first == ".cache_wav" || first == "voice" || first == "scripts" {
            return false
        }
        for seg in segments where seg.hasPrefix(".") {
            return false
        }
        return true
    }

    /// 校验 targetURL（解析符号链接与标准化后）是否严格位于 rootURL 目录内部（以尾随 `/` 防止同前缀兄弟目录绕过）。
    public static func isDescendant(_ targetURL: URL, ofRoot rootURL: URL) -> Bool {
        let rootResolved = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = rootResolved.hasSuffix("/") ? rootResolved : rootResolved + "/"
        let targetResolved = targetURL.resolvingSymlinksInPath().standardizedFileURL.path
        return targetResolved.hasPrefix(rootPrefix)
    }

    /// 检查从 `rootURL` 到 `targetURL` 路径链上是否存在符号链接；存在外部或内部 symlink 时返回 `true`。
    public static func containsSymlink(at targetURL: URL, within rootURL: URL) -> Bool {
        let fm = FileManager.default
        let rootStd = rootURL.standardizedFileURL.path
        let targetStd = targetURL.standardizedFileURL.path
        let rootPrefix = rootStd.hasSuffix("/") ? rootStd : rootStd + "/"
        guard targetStd == rootStd || targetStd.hasPrefix(rootPrefix) else {
            return true
        }
        let relative = targetStd == rootStd ? "" : String(targetStd.dropFirst(rootPrefix.count))
        var cursor = URL(fileURLWithPath: rootStd, isDirectory: true)
        if isSymlink(cursor, fm: fm) { return true }
        for seg in relative.split(separator: "/") where !seg.isEmpty {
            cursor.appendPathComponent(String(seg))
            if isSymlink(cursor, fm: fm) {
                return true
            }
        }
        return false
    }

    private static func isSymlink(_ url: URL, fm: FileManager) -> Bool {
        guard fm.fileExists(atPath: url.path) else { return false }
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let type = attrs[.type] as? FileAttributeType {
            return type == .typeSymbolicLink
        }
        return false
    }

    /// 将相对路径按 `/` 分段逐段做 URL path 百分号编码（保留 `/` 分隔符，安全编码空格、`?`、`#`、`%` 与非 ASCII）。
    public static func percentEncodeRelativePath(_ relativePath: String) -> String {
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?;#"))
        return relativePath
            .split(separator: "/", omittingEmptySubsequences: false)
            .map { seg in
                String(seg).addingPercentEncoding(withAllowedCharacters: allowed) ?? String(seg)
            }
            .joined(separator: "/")
    }

    /// 将相对 URL 路径安全追加到基础 URL，避免对已百分号编码的路径进行二次编码。
    public static func resolveRemoteURL(baseURL: URL, relativeOrEncodedPath: String) -> URL? {
        let trimmed = relativeOrEncodedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalizedPath = trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
        // 若传入已含合法百分号转义（如 %20、%E4%B8%AD），先单次解码再交由 URLComponents 统一编码，避免 %2520。
        let unescaped = normalizedPath.removingPercentEncoding ?? normalizedPath
        guard isSafeRelativePath(unescaped) else { return nil }

        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true) else {
            return nil
        }
        var basePath = components.percentEncodedPath
        if !basePath.hasSuffix("/") {
            basePath += "/"
        }
        components.percentEncodedPath = basePath + percentEncodeRelativePath(unescaped)
        return components.url
    }

    /// 清理本地文件名中不允许的字符，保留中文、字母、数字与常见标点。
    public static func sanitizeFilename(_ raw: String, fallback: String = "audiobook") -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = raw.components(separatedBy: invalid).joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? fallback : cleaned
    }
}
