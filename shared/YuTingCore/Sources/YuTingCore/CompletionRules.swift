import Foundation

public struct BookCompletionEvaluation: Equatable, Sendable {
    public let isFinished: Bool
    public let completedCount: Int
    public let totalChapters: Int
    public let completionRatio: Double
}

/// 整书完读判定不变量：
/// 仅当全书存在有效章节且全部章节（`allChapterIds`）均为已完成状态时才标记整书完读（或之前已显式完读保持不变）；
/// 仅下载并听完其中 1 章（即便它是“已下载的最后一章”）绝不能把整本书误标为 100% 完读。
public enum YuTingCompletionRules {
    public static func evaluate(
        allChapterIds: [String],
        completedChapterIds: Set<String>,
        previouslyFinished: Bool
    ) -> BookCompletionEvaluation {
        let uniqueTotal = Set(allChapterIds)
        let total = uniqueTotal.count
        guard total > 0 else {
            return BookCompletionEvaluation(
                isFinished: previouslyFinished,
                completedCount: 0,
                totalChapters: 0,
                completionRatio: 0.0
            )
        }
        let validCompleted = completedChapterIds.intersection(uniqueTotal)
        let allCompleted = uniqueTotal.isSubset(of: validCompleted)
        let finished = previouslyFinished || allCompleted
        let ratio = min(1.0, max(0.0, Double(validCompleted.count) / Double(total)))
        return BookCompletionEvaluation(
            isFinished: finished,
            completedCount: validCompleted.count,
            totalChapters: total,
            completionRatio: ratio
        )
    }
}
