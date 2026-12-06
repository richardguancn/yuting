import Foundation
import XCTest
@testable import YuTingCore

private struct MockHighlight: IndexedHighlight, Equatable, Sendable {
    let id: UUID
    let bookId: String
    let chapterId: String
    let paragraphId: String
    let charStart: Int
    let charEnd: Int
    let createdAt: Date
}

final class HighlightAndStatsPBTTests: XCTestCase {
    func testHighlightNormalizationAndIndexInvariant() {
        let edges: [(Int, Int)] = [(-5, -1), (-10, 0), (0, 0), (5, 2), (Int.min / 2, Int.min / 2)]
        PBT.check(
            "HighlightRangeAlwaysNonNegativeAndStrictOrdering",
            iterations: 800,
            edgeCases: edges,
            generator: { rng in
                (rng.nextInt(in: -500...500), rng.nextInt(in: -500...500))
            }
        ) { start, end in
            let r = NormalizedHighlightRange(start: start, end: end)
            return r.charStart >= 0 && r.charEnd > r.charStart
        }

        PBT.check(
            "HighlightIndexMatchesLinearFilterExactly",
            iterations: 300,
            generator: { rng in
                var items: [MockHighlight] = []
                for idx in 0..<rng.nextInt(in: 0...60) {
                    let s = rng.nextInt(in: -5...200)
                    let e = rng.nextInt(in: -5...200)
                    let norm = NormalizedHighlightRange(start: s, end: e)
                    items.append(MockHighlight(
                        id: UUID(),
                        bookId: "b\(rng.nextInt(in: 1...3))",
                        chapterId: "c\(rng.nextInt(in: 1...4))",
                        paragraphId: "p\(rng.nextInt(in: 1...6))",
                        charStart: norm.charStart,
                        charEnd: norm.charEnd,
                        createdAt: Date(timeIntervalSince1970: Double(idx))
                    ))
                }
                return items
            }
        ) { items in
            let index = HighlightLookupIndex(items: items)
            for b in ["b1", "b2", "b3"] {
                for c in ["c1", "c2", "c3", "c4"] {
                    for p in ["p1", "p2", "p3", "p4", "p5", "p6"] {
                        let got = index.query(bookId: b, chapterId: c, paragraphId: p).map(\.id)
                        let expected = items
                            .filter { $0.bookId == b && $0.chapterId == c && $0.paragraphId == p }
                            .sorted { $0.charStart < $1.charStart }
                            .map(\.id)
                        if got != expected { return false }
                    }
                }
            }
            // 测试归一化后去重：(-2, 5) 与 (0, 5) 必须视为相同范围
            var mutable = index
            let existing = MockHighlight(id: UUID(), bookId: "bx", chapterId: "cx", paragraphId: "px", charStart: 0, charEnd: 5, createdAt: Date())
            mutable.insert(existing)
            return mutable.containsDuplicate(bookId: "bx", chapterId: "cx", paragraphId: "px", start: -2, end: 5)?.id == existing.id
        }
    }

    func testCompletionRulesNeverFalseFinishPartialBook() {
        let completionEdges: [([String], Set<String>, Bool)] = [
            (["c1", "c2", "c3"], ["c1"], false),
            (["c1", "c2", "c3"], ["c3"], false),
            ([], ["c1"], false),
            (["c1", "c2"], ["c1", "c2", "ghost"], false)
        ]
        PBT.check(
            "PartialChaptersNeverMarkBookFinished",
            iterations: 800,
            edgeCases: completionEdges,
            generator: { rng -> ([String], Set<String>, Bool) in
                let count = rng.nextInt(in: 0...30)
                let all = (0..<count).map { "ch_\($0)" }
                let completedCount = count == 0 ? 0 : rng.nextInt(in: 0...count)
                var completed = Set<String>()
                for _ in 0..<completedCount where !all.isEmpty {
                    completed.insert(rng.pick(all))
                }
                if rng.nextBool(probabilityTrue: 0.2) {
                    completed.insert("phantom_chapter")
                }
                let prev = rng.nextBool(probabilityTrue: 0.1)
                return (all, completed, prev)
            }
        ) { sample in
            let (all, completed, prev) = sample
            let res = YuTingCompletionRules.evaluate(
                allChapterIds: all,
                completedChapterIds: completed,
                previouslyFinished: prev
            )
            let expectedRatioBound = res.completionRatio >= 0.0 && res.completionRatio <= 1.0 && !res.completionRatio.isNaN
            let allSet = Set(all)
            let trulyAllDone = !allSet.isEmpty && allSet.isSubset(of: completed)
            let finishInvariant = res.isFinished == (prev || trulyAllDone)
            let countInvariant = res.completedCount <= res.totalChapters
            return expectedRatioBound && finishInvariant && countInvariant
        }
    }
}
