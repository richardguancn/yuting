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

private struct StatsSnapshot: Codable {
    var dailySeconds: [String: Int]
    var bookStats: [String: BookListeningStat]
}

@MainActor
final class ReadingStatsStore: ObservableObject {
    @Published private(set) var dailySeconds: [String: Int] = [:]
    @Published private(set) var bookStats: [String: BookListeningStat] = [:]

    private let fileURL: URL
    private var lastFlushDate: Date = .distantPast
    private var isDirty = false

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
        df.locale = Locale(identifier: "zh_CN")
        df.dateFormat = "M/d"
        return df
    }()

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dataDir = docs.appendingPathComponent("YuTingData", isDirectory: true)
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        self.fileURL = dataDir.appendingPathComponent("stats.json")
        load()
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
            let label = key == todayKey ? "今天" : Self.shortDayFormatter.string(from: date)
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
        dailySeconds[todayKey, default: 0] += seconds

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
        entry.totalListenedSeconds += seconds
        if entry.firstListenedAt == nil {
            entry.firstListenedAt = now
        }
        entry.lastListenedAt = now
        bookStats[book.bookId] = entry

        isDirty = true
        if now.timeIntervalSince(lastFlushDate) >= 10 {
            flush()
        }
    }

    /// 标记章节已完成；若达成整书完读条件且此前未完读，返回 true。
    @discardableResult
    func markChapterCompleted(
        book: BookManifest,
        chapterId: String,
        downloadedChapterIds: Set<String>,
        isLastChapter: Bool
    ) -> Bool {
        let now = Date()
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
        entry.completedChapterIds.insert(chapterId)
        if entry.firstListenedAt == nil {
            entry.firstListenedAt = now
        }
        entry.lastListenedAt = now

        let allBookChapterIds = Set(book.chapters.map(\.id))
        let completedAllChapters = !allBookChapterIds.isEmpty && allBookChapterIds.isSubset(of: entry.completedChapterIds)
        let completedAllDownloaded = !downloadedChapterIds.isEmpty
            && downloadedChapterIds.isSubset(of: entry.completedChapterIds)
            && isLastChapter

        var newlyFinished = false
        if isLastChapter || completedAllChapters || completedAllDownloaded {
            if !entry.isFinished {
                entry.isFinished = true
                entry.finishedAt = now
                entry.completedCount += 1
                newlyFinished = true
            } else if isLastChapter {
                entry.finishedAt = now
            }
        }

        bookStats[book.bookId] = entry
        isDirty = true
        flush()
        return newlyFinished
    }

    func toggleBookFinished(book: BookManifest) {
        let now = Date()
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
        guard isDirty else { return }
        let snapshot = StatsSnapshot(dailySeconds: dailySeconds, bookStats: bookStats)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(snapshot) {
            try? data.write(to: fileURL, options: .atomic)
            isDirty = false
            lastFlushDate = Date()
        }
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode(StatsSnapshot.self, from: data) {
            dailySeconds = decoded.dailySeconds
            bookStats = decoded.bookStats
        }
    }

    static func formattedDuration(seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped < 60 {
            return "\(clamped) 秒"
        }
        let mins = clamped / 60
        if mins < 60 {
            return "\(mins) 分钟"
        }
        let hours = mins / 60
        let remMins = mins % 60
        if remMins == 0 {
            return "\(hours) 小时"
        }
        return "\(hours) 小时 \(remMins) 分"
    }
}
