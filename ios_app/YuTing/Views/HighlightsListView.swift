import SwiftUI

struct HighlightsListView: View {
    @ObservedObject var highlights: HighlightStore
    @ObservedObject var library: BookLibraryStore
    let onJumpToHighlight: (BookManifest, BookHighlight) -> Void

    @State private var searchText = ""
    @State private var selectedColor: HighlightColor?
    @State private var groupByBook = false
    @State private var shareItem: BookHighlight?

    private var filteredHighlights: [BookHighlight] {
        highlights.highlights.filter { item in
            if let selectedColor, item.color != selectedColor {
                return false
            }
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if q.isEmpty { return true }
            return item.quoteText.localizedCaseInsensitiveContains(q)
                || item.bookTitle.localizedCaseInsensitiveContains(q)
                || item.bookAuthor.localizedCaseInsensitiveContains(q)
                || item.chapterTitle.localizedCaseInsensitiveContains(q)
                || (item.note?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    private var groupedByBook: [(bookTitle: String, bookId: String, items: [BookHighlight])] {
        let dict = Dictionary(grouping: filteredHighlights, by: \.bookId)
        return dict.map { bookId, items in
            let sorted = items.sorted { $0.createdAt > $1.createdAt }
            return (bookTitle: sorted.first?.bookTitle ?? String(localized: "未知书籍"), bookId: bookId, items: sorted)
        }
        .sorted { lhs, rhs in
            (lhs.items.first?.createdAt ?? .distantPast) > (rhs.items.first?.createdAt ?? .distantPast)
        }
    }

    var body: some View {
        Group {
            if highlights.highlights.isEmpty {
                emptyState
            } else {
                List {
                    Section {
                        filterHeader
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))
                    .listRowBackground(Color.clear)

                    if filteredHighlights.isEmpty {
                        SearchEmptyView(query: searchText)
                    } else if groupByBook {
                        ForEach(groupedByBook, id: \.bookId) { group in
                            Section("\(group.bookTitle)（\(group.items.count)）") {
                                ForEach(group.items) { item in
                                    highlightRow(item)
                                }
                            }
                        }
                    } else {
                        Section("全部划线（\(filteredHighlights.count)）") {
                            ForEach(filteredHighlights) { item in
                                highlightRow(item)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("划线记录")
        .navigationBarTitleDisplayMode(.large)
        .searchable(text: $searchText, prompt: "搜索金句、想法、书名或作者")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    groupByBook.toggle()
                } label: {
                    Label(groupByBook ? String(localized: "按时间") : String(localized: "按书籍"), systemImage: groupByBook ? "clock" : "books.vertical")
                }
            }
        }
        .sheet(item: $shareItem) { item in
            let book = library.books.first(where: { $0.bookId == item.bookId })
            HighlightShareSheet(
                highlight: item,
                coverImage: book.flatMap { library.coverImage(for: $0) }
            )
        }
    }

    private var emptyState: some View {
        EmptyStatePlaceholder(
            systemImage: "highlighter",
            iconSize: 52,
            iconColor: BrandPalette.clownfishOrange.opacity(0.8),
            title: String(localized: "还没有划线记录"),
            subtitle: String(localized: "阅读有声书正文时，长按任意句子即可选中划线、记录想法并生成精美分享卡片。"),
            titleFont: .title3.weight(.semibold),
            horizontalPadding: 40
        )
        .background(Color(uiColor: .systemGroupedBackground))
    }

    private var filterHeader: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                colorFilterChip(title: String(localized: "全部"), color: nil)
                ForEach(HighlightColor.allCases) { color in
                    colorFilterChip(title: color.displayName, color: color)
                }
            }
        }
    }

    private func colorFilterChip(title: String, color: HighlightColor?) -> some View {
        let isSelected = selectedColor == color
        return Button {
            selectedColor = color
        } label: {
            HStack(spacing: 5) {
                if let color {
                    Circle()
                        .fill(color.swatchColor)
                        .frame(width: 10, height: 10)
                }
                Text(title)
                    .font(.caption.weight(isSelected ? .semibold : .regular))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                isSelected ? BrandPalette.clownfishOrange.opacity(0.16) : Color(uiColor: .secondarySystemGroupedBackground),
                in: Capsule()
            )
            .overlay(
                Capsule().stroke(isSelected ? BrandPalette.clownfishOrange : Color.secondary.opacity(0.2), lineWidth: 1)
            )
            .foregroundStyle(isSelected ? BrandPalette.clownfishOrange : .primary)
        }
        .buttonStyle(.plain)
    }

    private func highlightRow(_ item: BookHighlight) -> some View {
        let matchedBook = library.books.first(where: { $0.bookId == item.bookId })

        return HighlightItemRow(
            item: item,
            subtitle: "《\(item.bookTitle)》· \(item.chapterTitle)",
            timestampText: HighlightDateFormat.string(from: item.createdAt),
            noteBackground: true
        ) {
            HStack(spacing: 14) {
                Spacer()
                if let matchedBook {
                    Button {
                        onJumpToHighlight(matchedBook, item)
                    } label: {
                        Label("定位播放", systemImage: "play.circle")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(BrandPalette.oceanTeal)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    shareItem = item
                } label: {
                    Label("分享卡片", systemImage: "square.and.arrow.up")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(BrandPalette.clownfishOrange)
                }
                .buttonStyle(.plain)
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                highlights.delete(id: item.id)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }
}
