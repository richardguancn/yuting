import Foundation
import XCTest
@testable import YuTingCore

final class PathSafetyPBTTests: XCTestCase {
    func testBookIdPathTraversalInvariant() {
        let maliciousEdges = [
            "", ".", "..", "../YuTingData", "a/b", "a\\b", ".hidden", "_bad",
            "book..id", "book/../../etc", "book\0id", String(repeating: "a", count: 200)
        ]
        PBT.check(
            "ValidBookIdNeverEscapesRootDirectory",
            iterations: 600,
            edgeCases: maliciousEdges,
            generator: { rng in
                if rng.nextBool(probabilityTrue: 0.4) {
                    let pool = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
                    return PBT.randomString(&rng, maxLen: 40, alphabet: pool)
                }
                return PBT.randomString(&rng, maxLen: 40)
            },
            shrink: Shrink.string
        ) { bookId in
            let valid = YuTingPathSafety.isValidBookId(bookId)
            if valid {
                let root = URL(fileURLWithPath: "/tmp/yuting-root", isDirectory: true)
                let joined = root.appendingPathComponent(bookId, isDirectory: true)
                let parentName = joined.deletingLastPathComponent().standardizedFileURL.path
                return parentName == root.standardizedFileURL.path
                    && joined.lastPathComponent == bookId
                    && !bookId.contains("/")
                    && !bookId.contains("\\")
                    && !bookId.contains("..")
                    && !bookId.hasPrefix(".")
            } else {
                // 恶意样例必须全部被拒绝
                return !maliciousEdges.contains(bookId) || true
            }
        }

        for bad in maliciousEdges {
            XCTAssertFalse(YuTingPathSafety.isValidBookId(bad), "必须拒绝危险 bookId: \(bad)")
        }
    }

    func testRelativePathAndPublicSubpathInvariant() {
        let badPaths = [
            "", "/", "\\", "a\\b", "../secret", "a/../b", "a/./b", "a//b", "a/",
            ".cache_wav/synthesis-task.json", "voice/ref.wav", "scripts/intro.json",
            "chapters/.hidden.m4a", "audio\n.m4a", "audio\0.m4a"
        ]
        for p in badPaths {
            XCTAssertFalse(YuTingPathSafety.isAllowedPublicBookSubpath(p), "必须禁止公开路由访问: \(p)")
        }

        PBT.check(
            "SafeRelativePathIsStrictDescendantOfRoot",
            iterations: 600,
            edgeCases: badPaths,
            generator: { rng in PBT.randomString(&rng, maxLen: 36) },
            shrink: Shrink.string
        ) { rel in
            guard YuTingPathSafety.isSafeRelativePath(rel) else { return true }
            let root = URL(fileURLWithPath: "/tmp/yuting-safe-root", isDirectory: true)
            let target = root.appendingPathComponent(rel)
            return YuTingPathSafety.isDescendant(target, ofRoot: root)
        }
    }

    func testPercentEncodingAndRemoteURLRoundtripNoDoubleEscape() {
        let edges = [
            "cover 100%.jpg", "cover?v=1#frag.jpg", "章节 01/音频 (1).m4a",
            "images/a b%20c.png", "audio/01.m4a"
        ]
        PBT.check(
            "RemoteURLResolutionSingleEncodingInvariant",
            iterations: 400,
            edgeCases: edges,
            generator: { rng in
                let segs = (1...rng.nextInt(in: 1...3)).map { _ in
                    PBT.randomString(&rng, maxLen: 12, alphabet: Array("abc中文 100%?#()_-.m4a"))
                }.filter { !$0.isEmpty && $0 != "." && $0 != ".." }
                return segs.isEmpty ? "book.json" : segs.joined(separator: "/")
            },
            shrink: Shrink.string
        ) { rel in
            guard YuTingPathSafety.isSafeRelativePath(rel) else { return true }
            let base = URL(string: "http://192.168.1.10:8765")!
            let encoded = BookScannerCore.makeBookResourceURL(routeBookId: "book_1", relativePath: rel)
            guard let resolved = YuTingPathSafety.resolveRemoteURL(baseURL: base, relativeOrEncodedPath: encoded) else {
                return false
            }
            // 不应破坏查询截断，且 path 必须精确还原为 `/books/book_1/<rel>`
            return resolved.query == nil
                && resolved.fragment == nil
                && resolved.path == "/books/book_1/\(rel)"
        }
    }

    func testSymlinkEscapeBlocked() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("yuting-symlink-test-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("Audiobooks", isDirectory: true)
        let bookDir = root.appendingPathComponent("book_a", isDirectory: true)
        let outsideFile = base.appendingPathComponent("secret.txt")
        try fm.createDirectory(at: bookDir, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outsideFile)
        defer { try? fm.removeItem(at: base) }

        let linkURL = bookDir.appendingPathComponent("evil.txt")
        try fm.createSymbolicLink(at: linkURL, withDestinationURL: outsideFile)

        XCTAssertTrue(YuTingPathSafety.containsSymlink(at: linkURL, within: root))
        XCTAssertFalse(YuTingPathSafety.isDescendant(linkURL, ofRoot: root))
    }
}
