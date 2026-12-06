import Foundation

struct BookListeningStat: Codable, Equatable, Sendable {
    let bookId: String
    var bookTitle: String
    var bookAuthor: String
    var totalListenedSeconds: Int
    var completedChapterIds: Set<String>
    var isFinished: Bool
    var finishedAt: Date?
    var completedCount: Int
    var firstListenedAt: Date?
    var lastListenedAt: Date?
}

struct DailyListeningPoint: Identifiable, Equatable {
    let id: String
    let label: String
    let seconds: Int
    let isToday: Bool
}

private struct StatsSnapshot: Codable, Sendable {
    var dailySeconds: [String: Int]
    var bookStats: [String: BookListeningStat]
}

@MainActor
final class ReadingStatsStore: ObservableObject {
    @Published private(set) var dailySeconds: [String: Int] = [:]
    @Published private(set) var bookStats: [String: BookListeningStat] = [:]

    private let fileStore = JSONFileStore<StatsSnapshot>(fileName: "stats.json", debounceSeconds: 0.3)
    private var isDirty = false
    // 缓冲秒级听书时长，避免每秒修改 @Published 字典击穿 ReaderView/BookshelfView 引发全树重绘
    private var bufferedDailySeconds: [String: Int] = [:]
    private var bufferedBookSeconds: [String: (book: BookManifest, seconds: Int)] = [:]
    private var lastUICommitDate: Date = .distantPast

    private static let dayFormatter: DateFormatter = {
        let df = DateFormatter()
        df.calendar = Calendar(identifier: .gregorian)
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        return df
    }()

    private static let shortDayFormatter: DateFormatter = {
        let df = DateFormatter()
        df.calendar = Calendar(identifier: .gregorian)
        df.locale = Locale.current
        df.setLocalizedDateFormatFromTemplate("Md")
        return df
    }()

    init() {
        if let decoded = fileStore.loadSync() {
            dailySeconds = decoded.dailySeconds
            bookStats = decoded.bookStats
        }
    }

    var totalListenedSeconds: Int {
        dailySeconds.values.reduce(0, +)
    }

    var todayListenedSeconds: Int {
        let key = Self.dayFormatter.string(from: Date())
        return dailySeconds[key] ?? 0
    }

    var finishedBookCount: Int {
        bookStats.values.filter(\.isFinished).count
    }

    var currentStreakDays: Int {
        let calendar = Calendar.current
        var cursor = calendar.startOfDay(for: Date())
        let todayKey = Self.dayFormatter.string(from: cursor)
        if (dailySeconds[todayKey] ?? 0) <= 0 {
            guard let yesterday = calendar.date(byAdding: .day, value: -1, to: cursor) else { return 0 }
            cursor = yesterday
        }

        var streak = 0
        while true {
            let key = Self.dayFormatter.string(from: cursor)
            if (dailySeconds[key] ?? 0) > 0 {
                streak += 1
                guard let prev = calendar.date(byAdding: .day, value: -1, to: cursor) else { break }
                cursor = prev
            } else {
                break
            }
        }
        return streak
    }

    func recentDailyPoints(days: Int = 7) -> [DailyListeningPoint] {
        let count = max(1, days)
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let todayKey = Self.dayFormatter.string(from: today)

        return (0..<count).reversed().compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            let key = Self.dayFormatter.string(from: date)
            let label = key == todayKey ? String(localized: "今天") : Self.shortDayFormatter.string(from: date)
            return DailyListeningPoint(
                id: key,
                label: label,
                seconds: dailySeconds[key] ?? 0,
                isToday: key == todayKey
            )
        }
    }

    func recordListening(book: BookManifest, seconds: Int) {
        guard seconds > 0 else { return }
        let now = Date()
        let todayKey = Self.dayFormatter.string(from: now)
        bufferedDailySeconds[todayKey, default: 0] += seconds
        let prev = bufferedBookSeconds[book.bookId]?.seconds ?? 0
        bufferedBookSeconds[book.bookId] = (book, prev + seconds)
        isDirty = true

        // 播放稳态每 60 秒批量发布一次到 @Published，完全消除每秒重绘风暴
        if now.timeIntervalSince(lastUICommitDate) >= 60 {
            commitBufferedSeconds(now: now)
            fileStore.scheduleSave(StatsSnapshot(dailySeconds: dailySeconds, bookStats: bookStats))
        }
    }

    /// 供统计页打开、暂停或切章时立即把缓冲的秒数同步至 UI。
    func commitPendingToUI() {
        guard !bufferedDailySeconds.isEmpty || !bufferedBookSeconds.isEmpty else { return }
        commitBufferedSeconds(now: Date())
    }

    private func commitBufferedSeconds(now: Date) {
        if !bufferedDailySeconds.isEmpty {
            for (day, sec) in bufferedDailySeconds {
                dailySeconds[day, default: 0] += sec
            }
            bufferedDailySeconds.removeAll(keepingCapacity: true)
        }
        if !bufferedBookSeconds.isEmpty {
            for (bookId, item) in bufferedBookSeconds {
                var entry = statOrCreate(for: item.book, now: now)
                entry.totalListenedSeconds += item.seconds
                entry.lastListenedAt = now
                bookStats[bookId] = entry
            }
            bufferedBookSeconds.removeAll(keepingCapacity: true)
        }
        lastUICommitDate = now
    }

    /// 标记章节已完成；仅当全书所有章节均已完成时才标记整书完读，杜绝单章/部分章误判。
    @discardableResult
    func markChapterCompleted(
        book: BookManifest,
        chapterId: String,
        downloadedChapterIds: Set<String>,
        isLastChapter: Bool
    ) -> Bool {
        let now = Date()
        commitBufferedSeconds(now: now)
        var entry = statOrCreate(for: book, now: now)
        entry.completedChapterIds.insert(chapterId)
        entry.lastListenedAt = now

        let eval = YuTingCompletionRules.evaluate(
            allChapterIds: book.chapters.map(\.id),
            completedChapterIds: entry.completedChapterIds,
            previouslyFinished: entry.isFinished
        )

        var newlyFinished = false
        if eval.isFinished && !entry.isFinished {
            entry.isFinished = true
            entry.finishedAt = now
            entry.completedCount += 1
            newlyFinished = true
        } else if eval.isFinished && isLastChapter {
            entry.finishedAt = now
        }

        bookStats[book.bookId] = entry
        isDirty = true
        flush()
        return newlyFinished
    }

    func toggleBookFinished(book: BookManifest) {
        let now = Date()
        commitBufferedSeconds(now: now)
        var entry = statOrCreate(for: book, now: now)
        if entry.isFinished {
            entry.isFinished = false
            entry.finishedAt = nil
        } else {
            entry.isFinished = true
            entry.finishedAt = now
            entry.completedCount = max(1, entry.completedCount)
            for ch in book.chapters {
                entry.completedChapterIds.insert(ch.id)
            }
        }
        bookStats[book.bookId] = entry
        isDirty = true
        flush()
    }

    func isBookFinished(_ bookId: String) -> Bool {
        bookStats[bookId]?.isFinished ?? false
    }

    func isChapterCompleted(bookId: String, chapterId: String) -> Bool {
        bookStats[bookId]?.completedChapterIds.contains(chapterId) ?? false
    }

    func completedChapterCount(for book: BookManifest) -> Int {
        guard let completed = bookStats[book.bookId]?.completedChapterIds else { return 0 }
        return book.chapters.filter { completed.contains($0.id) }.count
    }

    func completionRatio(for book: BookManifest, currentProgress: BookProgress?) -> Double {
        if isBookFinished(book.bookId) {
            return 1.0
        }
        let totalMs = book.chapters.reduce(0) { $0 + max(0, $1.durationMs) }
        guard totalMs > 0 else { return 0 }

        let completedIds = bookStats[book.bookId]?.completedChapterIds ?? []
        var doneMs = 0
        for ch in book.chapters {
            if completedIds.contains(ch.id) {
                doneMs += max(0, ch.durationMs)
            } else if let currentProgress, currentProgress.chapterId == ch.id {
                doneMs += min(max(0, currentProgress.positionMs), max(0, ch.durationMs))
            }
        }
        return min(1.0, max(0.0, Double(doneMs) / Double(totalMs)))
    }

    func stat(for bookId: String) -> BookListeningStat? {
        bookStats[bookId]
    }

    func flush() {
        commitBufferedSeconds(now: Date())
        guard isDirty else { return }
        fileStore.flushSync(StatsSnapshot(dailySeconds: dailySeconds, bookStats: bookStats))
        isDirty = false
    }

    private func statOrCreate(for book: BookManifest, now: Date) -> BookListeningStat {
        var entry = bookStats[book.bookId] ?? BookListeningStat(
            bookId: book.bookId,
            bookTitle: book.title,
            bookAuthor: book.author,
            totalListenedSeconds: 0,
            completedChapterIds: [],
            isFinished: false,
            finishedAt: nil,
            completedCount: 0,
            firstListenedAt: now,
            lastListenedAt: now
        )
        entry.bookTitle = book.title
        entry.bookAuthor = book.author
        if entry.firstListenedAt == nil {
            entry.firstListenedAt = now
        }
        return entry
    }

    static func formattedDuration(seconds: Int) -> String {
        YuTingFormatters.statsDurationSummary(seconds: seconds)
    }
}
