import CryptoKit
import Foundation

/// 书库扫描纯逻辑与基于目录/清单 mtime 的增量缓存核心（跨 Mac UI/API 与基准测试共用）。
public struct ScannedFileVersion: Equatable, Sendable {
    public let size: Int
    public let tag: String

    public init(size: Int, tag: String) {
        self.size = size
        self.tag = tag
    }
}

public enum BookScannerCore {
    // 预编译正则表达式（消除每次扫盘对每本书重复编译 3 次正则）
    private static let leadingBracketRegex = try! NSRegularExpression(pattern: #"^[\[\(（【][^\]\)）】]{1,8}[\]\)）】]\s*"#)
    private static let trailingBracketRegex = try! NSRegularExpression(pattern: #"\s*[\[\(（【].*?[\]\)）】]\s*$"#)
    private static let authorWavRegex = try! NSRegularExpression(pattern: #"^author_[a-f0-9]{16}\.wav$"#)
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    public static func fileVersion(at url: URL) -> ScannedFileVersion? {
        var st = stat()
        guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        let size = Int(st.st_size)
        let tag = "\(st.st_dev)-\(st.st_ino)-\(st.st_size)-\(st.st_mtimespec.tv_sec)-\(st.st_mtimespec.tv_nsec)-\(st.st_ctimespec.tv_sec)-\(st.st_ctimespec.tv_nsec)"
        return ScannedFileVersion(size: size, tag: tag)
    }

    public static func authorRecordingKey(for author: String) -> String? {
        let ns = author as NSString
        var stripped = leadingBracketRegex.stringByReplacingMatches(
            in: author,
            range: NSRange(location: 0, length: ns.length),
            withTemplate: ""
        )
        let ns2 = stripped as NSString
        stripped = trailingBracketRegex.stringByReplacingMatches(
            in: stripped,
            range: NSRange(location: 0, length: ns2.length),
            withTemplate: ""
        )
        let normalized = stripped
            .precomposedStringWithCompatibilityMapping
            .folding(options: .caseInsensitive, locale: posixLocale)
        let name = String(String.UnicodeScalarView(normalized.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber:
                return true
            default:
                return false
            }
        }))
        guard !name.isEmpty else { return nil }
        return SHA256.hash(data: Data(name.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public static func isValidAuthorWavFilename(_ filename: String) -> Bool {
        let range = NSRange(location: 0, length: (filename as NSString).length)
        return authorWavRegex.firstMatch(in: filename, range: range) != nil
    }

    /// 构造基于路由目录名 `routeBookId` 的安全 URL 路径（使用目录名保证与 LocalHTTPServer 寻址一致，并对相对路径百分号编码）。
    public static func makeBookResourceURL(routeBookId: String, relativePath: String) -> String {
        let encodedSlug = YuTingPathSafety.percentEncodeRelativePath(routeBookId)
        let encodedRel = YuTingPathSafety.percentEncodeRelativePath(relativePath)
        return "/books/\(encodedSlug)/\(encodedRel)"
    }
}

/// 书目级 mtime 指纹：用于跳过未修改书籍目录的重复 `book.json` 解析与全章节 `stat()`。
public struct BookDirectoryFingerprint: Equatable, Sendable {
    public let dirMTime: TimeInterval
    public let manifestMTime: TimeInterval
    public let manifestSize: Int64
    public let voiceDirMTime: TimeInterval?

    public static func compute(for bookDir: URL) -> BookDirectoryFingerprint? {
        var dirSt = stat()
        guard stat(bookDir.path, &dirSt) == 0 else { return nil }
        let manifestURL = bookDir.appendingPathComponent("book.json")
        var manSt = stat()
        guard stat(manifestURL.path, &manSt) == 0, (manSt.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        let voiceDir = bookDir.appendingPathComponent("voice", isDirectory: true)
        var voiceSt = stat()
        let voiceMTime: TimeInterval? = stat(voiceDir.path, &voiceSt) == 0
            ? TimeInterval(voiceSt.st_mtimespec.tv_sec) + TimeInterval(voiceSt.st_mtimespec.tv_nsec) / 1_000_000_000
            : nil

        return BookDirectoryFingerprint(
            dirMTime: TimeInterval(dirSt.st_mtimespec.tv_sec) + TimeInterval(dirSt.st_mtimespec.tv_nsec) / 1_000_000_000,
            manifestMTime: TimeInterval(manSt.st_mtimespec.tv_sec) + TimeInterval(manSt.st_mtimespec.tv_nsec) / 1_000_000_000,
            manifestSize: manSt.st_size,
            voiceDirMTime: voiceMTime
        )
    }
}
