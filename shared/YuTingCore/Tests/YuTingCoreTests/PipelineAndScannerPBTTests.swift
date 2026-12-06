import Foundation
import XCTest
@testable import YuTingCore

final class PipelineAndScannerPBTTests: XCTestCase {
    func testLineChunkSplitterMatchesFullUTF8LinesUnderArbitrarySplits() {
        PBT.check(
            "LineSplitterChunkInvarianceAndUTF8Integrity",
            iterations: 500,
            generator: { rng in
                let lineCount = rng.nextInt(in: 1...30)
                let lines = (0..<lineCount).map { i in
                    "[\(i)] 中文测试𠀀😀 line-\(PBT.randomString(&rng, maxLen: 20, alphabet: Array("abcdef012345汉字")))"
                }
                let text = lines.joined(separator: rng.nextBool() ? "\n" : "\r\n")
                let splits = (0..<12).map { _ in rng.nextInt(in: 1...9) }
                return (lines, text, splits)
            }
        ) { expectedLines, fullText, splits in
            let data = Data(fullText.utf8)
            var splitter = LineChunkSplitter()
            var actual: [String] = []
            var pos = 0
            var stepIdx = 0
            while pos < data.count {
                let step = splits[stepIdx % splits.count]
                stepIdx += 1
                let end = min(data.count, pos + step)
                actual.append(contentsOf: splitter.append(data[pos..<end]))
                pos = end
            }
            actual.append(contentsOf: splitter.finishRemaining())
            return actual == expectedLines
        }
    }

    func testPipelineEventRouterNoDoubleScanAndNoProgressHijack() {
        var router = PipelineEventRouter()
        // 收到结构化事件后，后续中文完成日志不得重复触发 libraryChanged
        let e1 = router.process(line: #"@@YUTING_EVENT:{"event":"chapter_complete","chapter_id":"01"}"#, hasActiveTask: true)
        XCTAssertEqual(e1, [.libraryChanged])
        let e2 = router.process(line: "=== 完成 01: 第一章 ===", hasActiveTask: true)
        XCTAssertEqual(e2, [.logOnly("=== 完成 01: 第一章 ===")])

        // 包含 `[INFO] 1/2` 的噪音日志（非行首进度）不得篡改进度
        let e3 = router.process(line: "2026-12-06 INFO Downloading [shard] 1/2 model.safetensors", hasActiveTask: true)
        XCTAssertFalse(e3.contains(where: {
            if case .sentenceProgress = $0 { return true }
            return false
        }))

        // 标准行首进度必须正常识别
        let e4 = router.process(line: "[03_ch01] 12/317 (3%) - 示例文本", hasActiveTask: true)
        XCTAssertEqual(e4, [
            .logOnly("[03_ch01] 12/317 (3%) - 示例文本"),
            .sentenceProgress(chapterId: "03_ch01", current: 12, total: 317, preview: "示例文本")
        ])
    }

    func testBookScannerAuthorKeyAndURLSafety() {
        XCTAssertEqual(
            BookScannerCore.authorRecordingKey(for: "[美] 戴维·迈尔斯 (David Myers)"),
            BookScannerCore.authorRecordingKey(for: "戴维·迈尔斯")
        )
        XCTAssertTrue(BookScannerCore.isValidAuthorWavFilename("author_0123456789abcdef.wav"))
        XCTAssertFalse(BookScannerCore.isValidAuthorWavFilename("../author_0123456789abcdef.wav"))
    }
}
