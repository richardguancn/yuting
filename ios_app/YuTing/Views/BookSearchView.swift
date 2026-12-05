import SwiftUI

enum BookSearchScope {
    case singleBook(book: BookManifest, currentChapterId: String?)
    case allBooks(books: [BookManifest])
}

struct BookSearchView: View {
    let scope: BookSearchScope
    @ObservedObject var library: BookLibraryStore
    let onSelectBook: (BookManifest) -> Void
    let onSelectHit: (BookManifest, BookSearchHit) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var searchFieldFocused: Bool

    @State private var query: String = ""
    @State private var singleBookRange: SingleBookRange = .wholeBook
    @State private var isSearching = false
    @State private var result = BookSearchResult(matchedBooks: [], hits: [], truncated: false)
    @State private var searchTask: Task<Void, Never>?

    private enum SingleBookRange: Hashable {
        case wholeBook
        case currentChapter
    }

    private var isSingleBook: Bool {
        if case .singleBook = scope { return true }
        return false
    }

    private var navigationTitleText: String {
        switch scope {
        case .singleBook:
            return "搜本书内容"
        case .allBooks:
            return "搜索书库与内容"
        }
    }

    private var targetBooks: [BookManifest] {
        switch scope {
        case .singleBook(let book, _):
            return [book]
        case .allBooks(let books):
            return books
        }
    }

    private var currentChapterFilterId: String? {
        guard case .singleBook(_, let chId) = scope,
              singleBookRange == .currentChapter else {
            return nil
        }
        return chId
    }

    private var groupedHits: [(key: String, title: String, items: [BookSearchHit])] {
        var order: [String] = []
        var dict: [String: (title: String, items: [BookSearchHit])] = [:]

        for hit in result.hits {
            let groupKey = "\(hit.bookId)_\(hit.chapterId)"
            let groupTitle = isSingleBook ? hit.chapterTitle : "《\(hit.bookTitle)》· \(hit.chapterTitle)"
            if dict[groupKey] == nil {
                order.append(groupKey)
                dict[groupKey] = (title: groupTitle, items: [hit])
            } else {
                dict[groupKey]?.items.append(hit)
            }
        }
        return order.compactMap { k in
            dict[k].map { (key: k, title: $0.title, items: $0.items) }
        }
    }

    var body: some View {
        AppNavigationView {
            VStack(spacing: 0) {
                searchHeaderBar
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color(uiColor: .systemGroupedBackground))

                contentArea
            }
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
            .navigationTitle(navigationTitleText)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    searchFieldFocused = true
                }
            }
            .onDisappear {
                searchTask?.cancel()
            }
            .onValueChange(of: query) { _ in
                scheduleSearch()
            }
            .onValueChange(of: singleBookRange) { _ in
                scheduleSearch(immediate: true)
            }
        }
    }

    private var searchHeaderBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)

                TextField(
                    isSingleBook ? "搜索本书正文关键词（空格分隔多词）" : "搜索书名、作者或所有书籍正文内容",
                    text: $query
                )
                .focused($searchFieldFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit {
                    scheduleSearch(immediate: true)
                }

                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))

            if case .singleBook(_, let chId) = scope, chId != nil {
                Picker("搜索范围", selection: $singleBookRange) {
                    Text("全书").tag(SingleBookRange.wholeBook)
                    Text("仅当前章").tag(SingleBookRange.currentChapter)
                }
                .pickerStyle(.segmented)
            }
        }
    }

    @ViewBuilder
    private var contentArea: some View {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "text.magnifyingglass")
                    .font(.system(size: 46))
                    .foregroundStyle(BrandPalette.clownfishOrange.opacity(0.8))
                Text(isSingleBook ? "输入关键词快速定位书中语句" : "输入关键词检索全书库正文与书名")
                    .font(.headline)
                Text("点击搜索结果可直接定位到对应章节与音频播放位置。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 36)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isSearching {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在检索离线书籍内容...")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if result.matchedBooks.isEmpty && result.hits.isEmpty {
            SearchEmptyView(query: trimmed)
        } else {
            List {
                if !result.matchedBooks.isEmpty {
                    Section("相关书籍（\(result.matchedBooks.count)）") {
                        ForEach(result.matchedBooks) { book in
                            Button {
                                onSelectBook(book)
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    if let img = library.coverImage(for: book) {
                                        Image(uiImage: img)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 36, height: 48)
                                            .clipShape(RoundedRectangle(cornerRadius: 5))
                                    } else {
                                        RoundedRectangle(cornerRadius: 5)
                                            .fill(BrandPalette.oceanTeal.opacity(0.15))
                                            .frame(width: 36, height: 48)
                                            .overlay {
                                                Image(systemName: "book.closed.fill")
                                                    .font(.caption)
                                                    .foregroundStyle(BrandPalette.oceanTeal)
                                            }
                                    }

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(book.title)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        Text(book.author)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }

                                    Spacer()

                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                }

                if !result.hits.isEmpty {
                    Section {
                        ForEach(groupedHits, id: \.key) { group in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(group.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(BrandPalette.oceanTeal)
                                    .padding(.top, 4)

                                ForEach(group.items) { hit in
                                    Button {
                                        if let targetBook = targetBooks.first(where: { $0.bookId == hit.bookId }) {
                                            onSelectHit(targetBook, hit)
                                            dismiss()
                                        }
                                    } label: {
                                        HStack(alignment: .top, spacing: 10) {
                                            Text(BookContentSearchService.highlightedSnippet(hit.snippet, query: trimmed))
                                                .font(.subheadline)
                                                .lineSpacing(4)
                                                .multilineTextAlignment(.leading)
                                                .frame(maxWidth: .infinity, alignment: .leading)

                                            Text(TimeFormatter.string(fromMs: hit.audioStartMs))
                                                .font(.caption2.monospacedDigit())
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 3)
                                                .background(BrandPalette.clownfishOrange.opacity(0.12), in: Capsule())
                                                .foregroundStyle(BrandPalette.clownfishOrange)
                                        }
                                        .padding(.vertical, 6)
                                    }
                                    .buttonStyle(.plain)

                                    if hit.id != group.items.last?.id {
                                        Divider()
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    } header: {
                        Text(result.truncated
                             ? "正文匹配（已显示前 \(result.hits.count) 处）"
                             : "正文匹配（共 \(result.hits.count) 处）")
                    }
                }
            }
            .listStyle(.insetGrouped)
        }
    }

    private func scheduleSearch(immediate: Bool = false) {
        searchTask?.cancel()
        let currentQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !currentQuery.isEmpty else {
            isSearching = false
            result = BookSearchResult(matchedBooks: [], hits: [], truncated: false)
            return
        }

        isSearching = true
        let books = targetBooks
        let rootDir = library.rootDirectory
        let chapterFilter = currentChapterFilterId

        searchTask = Task {
            if !immediate {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            guard !Task.isCancelled else { return }

            let found = await BookContentSearchService.search(
                query: currentQuery,
                books: books,
                rootDirectory: rootDir,
                onlyChapterId: chapterFilter
            )
            guard !Task.isCancelled else { return }
            result = found
            isSearching = false
        }
    }
}
