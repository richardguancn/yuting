import Foundation
import XCTest
@testable import YuTingCore

private struct MockTimedSentence: TimedSentence {
    let startMs: Int
    let endMs: Int
}

final class TimelineAndSearchPBTTests: XCTestCase {
    func testTimelineMonotonicityAndPreAdvanceAlive() {
        // 验证：句间停顿为 240ms 时（<= 380ms），在下一句前 120ms 处（preAdvance = min(120, 120) = 120）应切换至下一句！
        let pair = [
            MockTimedSentence(startMs: 0, endMs: 1000),
            MockTimedSentence(startMs: 1240, endMs: 2000)
        ]
        XCTAssertEqual(YuTingTimeline.findActiveSentenceIndex(in: pair, atMs: 1050), 0)
        XCTAssertEqual(YuTingTimeline.findActiveSentenceIndex(in: pair, atMs: 1120), 1)

        PBT.check(
            "TimelineLookupMonotonicAndInBounds",
            iterations: 600,
            generator: { rng in
                let count = rng.nextInt(in: 1...40)
                var list: [MockTimedSentence] = []
                var cursor = rng.nextInt(in: 0...500)
                for _ in 0..<count {
                    let dur = rng.nextInt(in: 50...3000)
                    let gap = rng.nextInt(in: 0...1200)
                    list.append(MockTimedSentence(startMs: cursor, endMs: cursor + dur))
                    cursor += dur + gap
                }
                return list
            }
        ) { sentences in
            var prevIdx = 0
            let maxMs = (sentences.last?.endMs ?? 0) + 1000
            for t in stride(from: 0, through: maxMs, by: 45) {
                guard let idx = YuTingTimeline.findActiveSentenceIndex(in: sentences, atMs: t) else {
                    return false
                }
                if idx < 0 || idx >= sentences.count || idx < prevIdx {
                    return false
                }
                prevIdx = idx
            }
            return true
        }
    }

    func testSnippetNeverTruncatesLongSecondKeyword() {
        let text = "这是一段相当长的开场描述文本用于测试多个关键词在末尾出现时的摘要截断问题，最终出现了关键超级长检索短语在这里结束。"
        let snippet = BookSearchIndex.makeSnippet(text: text, keywords: ["这里", "关键超级长检索短语"], maxLength: 32)
        XCTAssertTrue(snippet.contains("关键超级长检索短语"), "摘要不得截断先出现的长第二关键词: \(snippet)")

        PBT.check(
            "SearchIndexMatchesBruteForceExactly",
            iterations: 120,
            generator: { rng in
                let words = ["春天", "人工智能", "算法", "Swift", "书库", "声音", "不变量", "测试"]
                let docCount = rng.nextInt(in: 5...25)
                let docs = (0..<docCount).map { idx in
                    let picked = (0..<rng.nextInt(in: 2...6)).map { _ in rng.pick(words) }.joined(separator: " ")
                    return (idx, picked)
                }
                let q = rng.nextBool() ? rng.pick(words) : "\(rng.pick(words)) \(rng.pick(words))"
                return (docs, q)
            }
        ) { docs, query in
            let fm = FileManager.default
            let dir = fm.temporaryDirectory.appendingPathComponent("yuting-search-pbt-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: dir) }

            var sources: [BookChapterSource] = []
            var payloads: [[String: Any]] = []
            for (idx, txt) in docs {
                let url = dir.appendingPathComponent("ch_\(idx).json")
                let jsonObj: [String: Any] = [
                    "chapter_id": "ch_\(idx)",
                    "paragraphs": [[
                        "id": "p1",
                        "sentences": [[
                            "id": "s_\(idx)",
                            "display_text": txt,
                            "start_ms": idx * 100
                        ]]
                    ]]
                ]
                payloads.append(jsonObj)
                let data = try JSONSerialization.data(withJSONObject: jsonObj)
                try data.write(to: url)
                sources.append(BookChapterSource(
                    bookId: "b1", bookTitle: "Book", chapterId: "ch_\(idx)",
                    chapterTitle: "Ch", chapterIndex: idx, alignmentURL: url
                ))
            }

            let index = BookSearchIndex()
            index.sync(chapters: sources)
            let got = Set(index.search(query: query, maxResults: 100).map(\.record.sentenceId))

            let kws = query.components(separatedBy: .whitespacesAndNewlines)
                .map { BookSearchIndex.fold($0) }.filter { !$0.isEmpty }
            let expected = Set(docs.compactMap { idx, txt -> String? in
                let f = BookSearchIndex.fold(txt)
                return kws.allSatisfy { f.contains($0) } ? "s_\(idx)" : nil
            })
            return got == expected
        }
    }
}
