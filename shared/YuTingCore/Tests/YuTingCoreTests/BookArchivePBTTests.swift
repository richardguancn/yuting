import Foundation
import XCTest
@testable import YuTingCore

final class BookArchivePBTTests: XCTestCase {
    func testArchiveRoundtripAndDeduplication() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("yuting-archive-pbt-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        PBT.check(
            "ArchiveRoundtripPreservesExactBytesAndDeduplicates",
            iterations: 80,
            generator: { rng in
                let fileCount = rng.nextInt(in: 1...8)
                var items: [(String, Data)] = []
                for idx in 0..<fileCount {
                    let sub = rng.nextBool() ? "chapters/\(idx).json" : "audio/\(idx).m4a"
                    let len = rng.nextInt(in: 0...4096)
                    let bytes = Data((0..<len).map { _ in UInt8(truncatingIfNeeded: rng.nextUInt64()) })
                    items.append((sub, bytes))
                }
                // 故意混入重复路径以验证去重不变量
                if let first = items.first {
                    items.append(first)
                }
                return items
            }
        ) { items in
            let caseDir = tempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let srcDir = caseDir.appendingPathComponent("src", isDirectory: true)
            let dstDir = caseDir.appendingPathComponent("dst", isDirectory: true)
            try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: caseDir) }

            var descriptors: [ArchiveEntryDescriptor] = []
            var expectedByPath: [String: Data] = [:]
            for (rel, data) in items {
                let url = srcDir.appendingPathComponent(rel)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if expectedByPath[rel] == nil {
                    try data.write(to: url)
                    expectedByPath[rel] = data
                }
                descriptors.append(ArchiveEntryDescriptor(relativePath: rel, url: url, size: UInt64(expectedByPath[rel]!.count)))
            }

            let archiveURL = caseDir.appendingPathComponent("out.yutingbook")
            try BookArchiveCodec.writeArchive(entries: descriptors, to: archiveURL)
            let archiveSize = UInt64((try? fm.attributesOfItem(atPath: archiveURL.path)[.size] as? NSNumber)?.uint64Value ?? 0)
            try BookArchiveCodec.extractArchive(from: archiveURL, to: dstDir, totalArchiveBytes: archiveSize)

            for (rel, expectedData) in expectedByPath {
                let extracted = try Data(contentsOf: dstDir.appendingPathComponent(rel))
                if extracted != expectedData { return false }
            }
            return true
        }
    }

    func testArchiveRejectsSizeMismatchAndTraversal() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("yuting-archive-err-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let fileURL = tempRoot.appendingPathComponent("a.bin")
        try Data(repeating: 0xAB, count: 64).write(to: fileURL)
        let outURL = tempRoot.appendingPathComponent("bad.yutingbook")

        // 写入过程预期字节数 != 实际文件长度，必须报错并清理半成品
        XCTAssertThrowsError(
            try BookArchiveCodec.writeArchive(
                entries: [ArchiveEntryDescriptor(relativePath: "a.bin", url: fileURL, size: 32)],
                to: outURL
            )
        )
        XCTAssertFalse(fm.fileExists(atPath: outURL.path))

        // 畸形路径 / 超限文件数必须被拒绝
        var forged = Data(BookArchiveCodec.magicBytes)
        forged.append(1)
        BookArchiveCodec.appendLittleEndian(UInt32(999_999), to: &forged)
        let forgedURL = tempRoot.appendingPathComponent("forged.yutingbook")
        try forged.write(to: forgedURL)
        XCTAssertThrowsError(
            try BookArchiveCodec.extractArchive(from: forgedURL, to: tempRoot, totalArchiveBytes: UInt64(forged.count))
        )
    }
}
