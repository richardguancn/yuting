import Charts
import SwiftUI

struct ReadingStatsView: View {
    @ObservedObject var stats: ReadingStatsStore
    @ObservedObject var library: BookLibraryStore
    @ObservedObject var settings: ReadingSettingsStore
    @ObservedObject var highlights: HighlightStore
    let onOpenBook: (BookManifest) -> Void

    private var dailyPoints: [DailyListeningPoint] {
        stats.recentDailyPoints(days: 7)
    }

    private var sortedBookEntries: [(book: BookManifest?, stat: BookListeningStat?, progress: BookProgress?)] {
        var result: [(book: BookManifest?, stat: BookListeningStat?, progress: BookProgress?)] = []
        var seenIds = Set<String>()

        for book in library.books {
            seenIds.insert(book.bookId)
            result.append((book, stats.stat(for: book.bookId), settings.progress(for: book.bookId)))
        }

        for (bookId, stat) in stats.bookStats where !seenIds.contains(bookId) {
            result.append((nil, stat, settings.progress(for: bookId)))
        }

        return result.sorted { lhs, rhs in
            let lTime = lhs.stat?.lastListenedAt ?? lhs.progress?.updatedAt ?? .distantPast
            let rTime = rhs.stat?.lastListenedAt ?? rhs.progress?.updatedAt ?? .distantPast
            if lTime != rTime { return lTime > rTime }
            return (lhs.stat?.totalListenedSeconds ?? 0) > (rhs.stat?.totalListenedSeconds ?? 0)
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                summaryGrid
                weeklyChartCard
                booksProgressSection
            }
            .padding(.horizontal, BrandPalette.pagePadding)
            .padding(.vertical, 14)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("播放统计")
        .navigationBarTitleDisplayMode(.large)
    }

    private var summaryGrid: some View {
        let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
        return LazyVGrid(columns: columns, spacing: 12) {
            statTile(
                title: "累计听书",
                value: ReadingStatsStore.formattedDuration(seconds: stats.totalListenedSeconds),
                icon: "headphones",
                tint: BrandPalette.clownfishOrange
            )
            statTile(
                title: "今日已听",
                value: ReadingStatsStore.formattedDuration(seconds: stats.todayListenedSeconds),
                icon: "sun.max.fill",
                tint: BrandPalette.oceanTeal
            )
            statTile(
                title: "连续听书",
                value: "\(stats.currentStreakDays) 天",
                icon: "flame.fill",
                tint: BrandPalette.clownfishOrange
            )
            statTile(
                title: "已听完 / 划线",
                value: "\(stats.finishedBookCount) 本 · \(highlights.highlights.count) 条",
                icon: "checkmark.seal.fill",
                tint: BrandPalette.oceanTeal
            )
        }
    }

    private func statTile(title: String, value: String, icon: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: icon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.headline.weight(.bold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: BrandPalette.cardRadius))
    }

    private var weeklyChartCard: some View {
        let maxMins = max(10.0, Double(dailyPoints.map(\.seconds).max() ?? 0) / 60.0)
        let scaleMax = Int(ceil(maxMins * 1.2))
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("近 7 天听书趋势")
                    .font(.headline)
                Spacer()
                Text("单位：分钟")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if #available(iOS 16.0, *) {
                Chart(dailyPoints) { point in
                    BarMark(
                        x: .value("日期", point.label),
                        y: .value("时长", Double(point.seconds) / 60)
                    )
                    .foregroundStyle(barColor(for: point))
                    .cornerRadius(6)
                }
                .chartYScale(domain: 0...scaleMax)
                .frame(height: 170)
            } else {
                weeklyBars(scaleMax: scaleMax)
            }
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: BrandPalette.cardRadius))
    }

    private func barColor(for point: DailyListeningPoint) -> Color {
        point.isToday ? BrandPalette.clownfishOrange : BrandPalette.oceanTeal.opacity(0.65)
    }

    private func weeklyBars(scaleMax: Int) -> some View {
        HStack(alignment: .bottom, spacing: 6) {
            ForEach(dailyPoints) { point in
                let minutes = Double(point.seconds) / 60
                VStack(spacing: 4) {
                    if point.seconds > 0 {
                        Text(minutes.formatted(.number.precision(.fractionLength(0...1))))
                            .font(.caption2.monospacedDigit())
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    RoundedRectangle(cornerRadius: 5)
                        .fill(barColor(for: point))
                        .frame(height: 120 * minutes / Double(scaleMax))
                    Text(point.label)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(point.label)，\(ReadingStatsStore.formattedDuration(seconds: point.seconds))")
            }
        }
        .frame(height: 170, alignment: .bottom)
    }

    private var booksProgressSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("书籍收听记录")
                .font(.headline)

            if sortedBookEntries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "chart.bar.doc.horizontal")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("开始听书后，这里会自动统计每本书的收听时长与完成度。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: BrandPalette.cardRadius))
            } else {
                ForEach(Array(sortedBookEntries.enumerated()), id: \.offset) { _, entry in
                    bookStatRow(book: entry.book, stat: entry.stat, progress: entry.progress)
                }
            }
        }
    }

    @ViewBuilder
    private func bookStatRow(book: BookManifest?, stat: BookListeningStat?, progress: BookProgress?) -> some View {
        let title = book?.title ?? stat?.bookTitle ?? "未知书籍"
        let author = book?.author ?? stat?.bookAuthor ?? ""
        let listenedSec = stat?.totalListenedSeconds ?? 0
        let isFinished = stat?.isFinished ?? false
        let ratio = book.map { stats.completionRatio(for: $0, currentProgress: progress) } ?? (isFinished ? 1.0 : 0.0)
        let highlightCount = book.map { highlights.highlightCount(for: $0.bookId) } ?? 0

        Button {
            if let book {
                onOpenBook(book)
            }
        } label: {
            HStack(spacing: 12) {
                if let book, let cover = library.coverImage(for: book) {
                    Image(uiImage: cover)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 50, height: 68)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                } else {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(BrandPalette.oceanTeal.opacity(0.15))
                        .frame(width: 50, height: 68)
                        .overlay {
                            Image(systemName: "book.closed.fill")
                                .foregroundStyle(BrandPalette.oceanTeal)
                        }
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if isFinished {
                            Text("已听完")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(BrandPalette.clownfishOrange.opacity(0.16), in: Capsule())
                                .foregroundStyle(BrandPalette.clownfishOrange)
                        }
                    }

                    if !author.isEmpty {
                        Text(author)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    ProgressView(value: ratio)
                        .tint(isFinished ? BrandPalette.clownfishOrange : BrandPalette.oceanTeal)

                    HStack {
                        Text("已听 \(ReadingStatsStore.formattedDuration(seconds: listenedSec))")
                        Spacer()
                        if let book {
                            let doneCh = stats.completedChapterCount(for: book)
                            Text("\(doneCh)/\(book.chapters.count) 章 · \(Int(round(ratio * 100)))%")
                        } else if highlightCount > 0 {
                            Text("\(highlightCount) 条划线")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: BrandPalette.cardRadius))
        }
        .buttonStyle(.plain)
        .disabled(book == nil)
    }
}
