import Foundation

/// 时间轴句子二分查找：修复句间停顿 ≤ 380ms 时提前预切成为死分支的反例，
/// 并保证当时间轴单调递增时返回的索引单调不减。
public protocol TimedSentence {
    var startMs: Int { get }
    var endMs: Int { get }
}

public enum YuTingTimeline {
    /// 返回在 `ms` 时刻命中的句子下标（`0..<sentences.count`），空列表返回 `nil`。
    public static func findActiveSentenceIndex<S: TimedSentence>(in sentences: [S], atMs ms: Int) -> Int? {
        guard !sentences.isEmpty else { return nil }
        var low = 0
        var high = sentences.count - 1
        var candidateIndex: Int?

        while low <= high {
            let mid = (low + high) / 2
            if sentences[mid].startMs <= ms {
                candidateIndex = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }

        guard let idx = candidateIndex else { return 0 }
        let hit = sentences[idx]
        if ms <= hit.endMs {
            return idx
        }
        if idx + 1 < sentences.count {
            let next = sentences[idx + 1]
            let gap = max(0, next.startMs - hit.endMs)
            // 允许在下一句开始前至多提前 min(120ms, gap / 2) 切句，避免紧邻句提前跳转，
            // 同时保证长停顿时超过 hit.endMs + 380ms 仍能及时过渡。
            let preAdvanceWindow = min(120, gap / 2)
            let switchThreshold = min(hit.endMs + 380, next.startMs - preAdvanceWindow)
            if ms >= switchThreshold {
                return idx + 1
            }
        }
        return idx
    }
}
