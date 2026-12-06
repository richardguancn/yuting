import SwiftUI
import UniformTypeIdentifiers

private struct ReaderDestination: Hashable {
    let book: BookManifest
    let jumpTarget: ReaderJumpTarget?
    var mode: ReaderDisplayMode = .reading
}

struct BookshelfView: View {
    @ObservedObject var library: BookLibraryStore
    @ObservedObject var settings: ReadingSettingsStore
    @ObservedObject var stats: ReadingStatsStore
    @ObservedObject var highlights: HighlightStore
    @ObservedObject var vocabulary: VocabularyStore
    @ObservedObject var player: AudioPlayerManager
    @ObservedObject var sync: SyncService
    @ObservedObject var p2p: P2PTransferService

    @State private var destination: ShelfDestination?
    @State private var showGlobalSearch = false
    @State private var showParentGate = false
    @State private var showSyncSheet = false
    @State private var showP2PSheet = false
    @State private var p2pPreselectedBook: BookManifest?
    @State private var showFolderImporter = false
    @State private var showPackageImporter = false
    @State private var shelfFilter: ShelfFilter = .all
    @State private var packageStatusMessage: String?

    private enum ShelfDestination: Hashable {
        case reader(ReaderDestination)
        case stats
        case highlights
        case vocabulary
    }

    private enum ShelfFilter: String, CaseIterable, Identifiable {
        case all
        case listening
        case finished

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .all: return String(localized: "全部")
            case .listening: return String(localized: "在听")
            case .finished: return String(localized: "已听完")
            }
        }
    }

    private let columns = [
        GridItem(.adaptive(minimum: 154, maximum: 200), spacing: 18)
    ]

    private var lastReadBook: BookManifest? {
        guard let lastId = settings.lastBookId else { return library.books.first }
        return library.books.first(where: { $0.bookId == lastId }) ?? library.books.first
    }

    private var filteredBooks: [BookManifest] {
        switch shelfFilter {
        case .all:
            return library.books
        case .listening:
            return library.books.filter { !stats.isBookFinished($0.bookId) }
        case .finished:
            return library.books.filter { stats.isBookFinished($0.bookId) }
        }
    }

    private var yutingBookUTType: UTType {
        UTType(filenameExtension: "yutingbook") ?? .data
    }

    var body: some View {
        AppNavigationView {
            ZStack(alignment: .bottom) {
                Color(uiColor: .systemGroupedBackground).ignoresSafeArea()

                if library.books.isEmpty {
                    emptyStateView
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            if let featured = lastReadBook {
                                continueListeningCard(featured)
                            }

                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    Text("我的书架")
                                        .font(.title3.weight(.bold))

                                    Spacer()

                                    filterBar
                                }
                                .padding(.horizontal, BrandPalette.pagePadding)

                                if filteredBooks.isEmpty {
                                    Text(shelfFilter == .finished ? String(localized: "还没有标为“已听完”的书籍。") : String(localized: "当前没有正在收听的书籍。"))
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 36)
                                } else {
                                    LazyVGrid(columns: columns, spacing: 20) {
                                        ForEach(filteredBooks) { book in
                                            bookGridCard(book)
                                        }
                                    }
                                    .padding(.horizontal, BrandPalette.pagePadding)
                                }
                            }
                            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: shelfFilter)
                        }
                        .padding(.top, 12)
                        .padding(.bottom, player.currentBook != nil ? 96 : 28)
                    }
                    .refreshable {
                        library.reload()
                    }
                }

                MiniPlayerBar(player: player, library: library) {
                    if let book = player.currentBook {
                        openReader(book: book, jumpTarget: nil, mode: .lyrics)
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            .animation(.spring(response: 0.32, dampingFraction: 0.85), value: player.currentBook?.bookId)
            .navigationTitle(settings.isChildModeEnabled ? String(localized: "鱼听 · 儿童认字") : String(localized: "鱼听"))
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if settings.isChildModeEnabled {
                        Button {
                            destination = .vocabulary
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "character.book.closed.zh")
                                Text("生字本")
                                if vocabulary.unmasteredCount > 0 {
                                    Text("\(vocabulary.unmasteredCount)")
                                        .font(.caption2.weight(.bold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(BrandPalette.clownfishOrange, in: Capsule())
                                        .foregroundStyle(.white)
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(BrandPalette.oceanTeal)
                        }
                        .accessibilityLabel("打开生字本")
                        .accessibilityValue(String(localized: "\(vocabulary.unmasteredCount) 个待掌握生字"))
                    } else {
                        Button {
                            showGlobalSearch = true
                        } label: {
                            Image(systemName: "magnifyingglass")
                        }
                        .accessibilityLabel("搜索书籍与内容")
                    }

                    shelfMoreMenu
                }
            }
            .appDestination(item: $destination) { destination in
                destinationView(destination)
            }
            .sheet(isPresented: $showParentGate) {
                ParentGateSheet {
                    settings.exitChildMode(player: player)
                }
            }
            .sheet(isPresented: $showGlobalSearch) {
                BookSearchView(
                    scope: .allBooks(books: library.books),
                    library: library,
                    onSelectBook: { chosenBook in
                        openReader(book: chosenBook, jumpTarget: nil, mode: .reading)
                    },
                    onSelectHit: { chosenBook, hit in
                        openReader(
                            book: chosenBook,
                            jumpTarget: ReaderJumpTarget(chapterId: hit.chapterId, startMs: hit.audioStartMs, sentenceId: hit.sentenceId),
                            mode: .reading
                        )
                    }
                )
            }
            .sheet(isPresented: $showSyncSheet) {
                ServerSyncView(sync: sync, library: library, settings: settings, player: player)
            }
            .sheet(isPresented: $showP2PSheet) {
                P2PTransferView(p2p: p2p, library: library, preselectedBook: p2pPreselectedBook)
            }
            .fileImporter(
                isPresented: $showFolderImporter,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let first = urls.first {
                    library.importFolder(from: first)
                }
            }
            .fileImporter(
                isPresented: $showPackageImporter,
                allowedContentTypes: [yutingBookUTType, .data],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let first = urls.first {
                    Task {
                        if let manifest = await library.importPackageFile(from: first) {
                            player.refreshBook(manifest)
                            packageStatusMessage = String(localized: "已成功导入《\(manifest.title)》。")
                        } else if let err = library.errorMessage {
                            packageStatusMessage = String(localized: "导入失败：\(err)")
                            library.errorMessage = nil
                        }
                    }
                }
            }
            .alert("提示", isPresented: Binding(
                get: { library.errorMessage != nil || packageStatusMessage != nil },
                set: {
                    if !$0 {
                        library.errorMessage = nil
                        packageStatusMessage = nil
                    }
                }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(library.errorMessage ?? packageStatusMessage ?? "")
            }
        }
    }

    private var shelfMoreMenu: some View {
        Menu {
            if settings.isChildModeEnabled {
                Button {
                    showParentGate = true
                } label: {
                    Label("退出儿童模式", systemImage: "lock")
                }
            } else {
                Button {
                    showSyncSheet = true
                } label: {
                    Label("Mac 局域网传书", systemImage: "desktopcomputer.and.arrow.down")
                }
                Button {
                    p2pPreselectedBook = nil
                    showP2PSheet = true
                } label: {
                    Label("P2P 点对点传书", systemImage: "dot.radiowaves.left.and.right")
                }
                Button {
                    showPackageImporter = true
                } label: {
                    Label("导入 .yutingbook 离线包", systemImage: "shippingbox")
                }
                Button {
                    showFolderImporter = true
                } label: {
                    Label("从“文件”导入书籍文件夹", systemImage: "folder.badge.plus")
                }

                Divider()

                Button {
                    destination = .stats
                } label: {
                    Label("播放统计", systemImage: "chart.bar.xaxis")
                }
                Button {
                    destination = .highlights
                } label: {
                    Label("划线记录", systemImage: "highlighter")
                }
                if ReadingSettingsStore.supportsChineseLearningFeatures {
                    Button {
                        destination = .vocabulary
                    } label: {
                        Label("我的生字本 (\(vocabulary.items.count))", systemImage: "character.book.closed.zh")
                    }
                    Button {
                        settings.enterChildMode(player: player)
                    } label: {
                        Label("进入儿童认字模式", systemImage: "face.smiling")
                    }
                }

                Divider()

                Menu {
                    ForEach(AppLanguage.allCases) { lang in
                        Button {
                            guard settings.appLanguage != lang else { return }
                            settings.appLanguage = lang
                            packageStatusMessage = String(localized: "已切换语言，重新打开应用后完全生效。")
                        } label: {
                            if settings.appLanguage == lang {
                                Label {
                                    if lang == .system {
                                        Text(lang.displayName)
                                    } else {
                                        Text(verbatim: lang.displayName)
                                    }
                                } icon: {
                                    Image(systemName: "checkmark")
                                }
                            } else {
                                if lang == .system {
                                    Text(lang.displayName)
                                } else {
                                    Text(verbatim: lang.displayName)
                                }
                            }
                        }
                    }
                } label: {
                    Label("语言", systemImage: "globe")
                }

                Button {
                    library.reload()
                } label: {
                    Label("刷新本地书架", systemImage: "arrow.clockwise")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("书架更多操作")
    }

    private func openReader(book: BookManifest, jumpTarget: ReaderJumpTarget?, mode: ReaderDisplayMode = .reading) {
        destination = .reader(ReaderDestination(book: book, jumpTarget: jumpTarget, mode: mode))
    }

    @ViewBuilder
    private func destinationView(_ destination: ShelfDestination) -> some View {
        switch destination {
        case .reader(let reader):
            ReaderView(
                book: reader.book,
                library: library,
                settings: settings,
                player: player,
                highlights: highlights,
                stats: stats,
                vocabulary: vocabulary,
                initialJump: reader.jumpTarget,
                initialMode: reader.mode
            )
            .id(reader)
        case .vocabulary:
            VocabularyBookView(vocabulary: vocabulary) { savedChar in
                if let book = library.books.first(where: { $0.bookId == savedChar.bookId }) {
                    openReader(book: book, jumpTarget: ReaderJumpTarget(chapterId: savedChar.chapterId, startMs: savedChar.audioStartMs))
                }
            }
        case .stats:
            ReadingStatsView(stats: stats, library: library, settings: settings, highlights: highlights) { book in
                openReader(book: book, jumpTarget: nil)
            }
        case .highlights:
            HighlightsListView(highlights: highlights, library: library) { book, item in
                openReader(book: book, jumpTarget: ReaderJumpTarget(chapterId: item.chapterId, startMs: item.audioStartMs,
                                                                  sentenceId: item.sentenceId))
            }
        }
    }

    private var filterBar: some View {
        HStack(spacing: 6) {
            ForEach(ShelfFilter.allCases) { item in
                let selected = shelfFilter == item
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        shelfFilter = item
                    }
                } label: {
                    Text(item.displayName)
                        .font(.caption.weight(selected ? .semibold : .regular))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            selected ? BrandPalette.clownfishOrange : Color(uiColor: .secondarySystemGroupedBackground),
                            in: Capsule()
                        )
                        .foregroundStyle(selected ? .white : .secondary)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var emptyStateView: some View {
        EmptyStatePlaceholder(
            systemImage: "headphones.circle.fill",
            iconSize: 68,
            iconColor: BrandPalette.clownfishOrange,
            title: String(localized: "书架还是空的"),
            subtitle: String(localized: "你可以连接 Mac 书库下载离线有声书，或使用 P2P 点对点传书接收好友分享的书籍。"),
            titleFont: .title2.weight(.bold)
        ) {
            VStack(spacing: 14) {
                HStack(spacing: 12) {
                    Button {
                        showSyncSheet = true
                    } label: {
                        Label("连接 Mac 传书", systemImage: "arrow.down.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 12)
                            .background(BrandPalette.clownfishOrange, in: Capsule())
                            .foregroundStyle(.white)
                    }

                    Button {
                        p2pPreselectedBook = nil
                        showP2PSheet = true
                    } label: {
                        Label("P2P 接收", systemImage: "dot.radiowaves.left.and.right")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 12)
                            .background(BrandPalette.oceanTeal, in: Capsule())
                            .foregroundStyle(.white)
                    }
                }
                .padding(.top, 6)

                Button("或导入 .yutingbook / 有声书文件夹") {
                    showPackageImporter = true
                }
                .font(.footnote)
                .foregroundStyle(BrandPalette.oceanTeal)
            }
        }
    }

    private func continueListeningCard(_ book: BookManifest) -> some View {
        let saved = settings.progress(for: book.bookId)
        let isFinished = stats.isBookFinished(book.bookId)
        let chTitle = saved.flatMap { p in book.chapters.first(where: { $0.id == p.chapterId })?.title }
            ?? book.chapters.first?.title
            ?? ""

        return HStack(spacing: 14) {
            coverView(book, width: 64, height: 88, isFinished: isFinished)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(isFinished ? String(localized: "已听完") : String(localized: "继续听书"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isFinished ? BrandPalette.oceanTeal : BrandPalette.clownfishOrange)

                    if let stat = stats.stat(for: book.bookId), stat.totalListenedSeconds > 0 {
                        Text("· 累计 \(ReadingStatsStore.formattedDuration(seconds: stat.totalListenedSeconds))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Text(book.title)
                    .font(.headline)
                    .lineLimit(1)

                Text(chTitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 10) {
                    Button {
                        if isFinished, let firstChapter = book.chapters.first {
                            player.loadChapter(book: book, chapter: firstChapter, startMs: 0, autoPlay: true)
                        } else {
                            player.openBook(book, autoPlay: true)
                        }
                        openReader(book: book, jumpTarget: nil)
                    } label: {
                        Label(isFinished ? String(localized: "重听一遍") : String(localized: "继续播放"), systemImage: isFinished ? "arrow.counterclockwise" : "play.fill")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(BrandPalette.clownfishOrange, in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(PressScaleButtonStyle(scale: 0.95))

                    if let saved, !isFinished {
                        Text(TimeFormatter.string(fromMs: saved.positionMs))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 2)
            }

            Spacer()
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: BrandPalette.cardRadius))
        .padding(.horizontal, BrandPalette.pagePadding)
        .onTapGesture {
            openReader(book: book, jumpTarget: nil)
        }
    }

    private func bookGridCard(_ book: BookManifest) -> some View {
        let readyCount = library.readableChapterCount(for: book)
        let isFinished = stats.isBookFinished(book.bookId)
        let hlCount = highlights.highlightCount(for: book.bookId)

        return Button {
            openReader(book: book, jumpTarget: nil)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                coverView(book, width: nil, height: 210, isFinished: isFinished)

                Text(book.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(book.author)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    Text("已离线 \(readyCount)/\(book.chapters.count) 章")
                        .font(.caption2)
                        .foregroundStyle(BrandPalette.oceanTeal)

                    Spacer()

                    if hlCount > 0 {
                        Label("\(hlCount)", systemImage: "highlighter")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleButtonStyle(scale: 0.97))
        .contextMenu {
            Button {
                openReader(book: book, jumpTarget: nil)
            } label: {
                Label("打开阅读", systemImage: "book.open")
            }
            if !settings.isChildModeEnabled {
                Button {
                    p2pPreselectedBook = book
                    showP2PSheet = true
                } label: {
                    Label("P2P 分享给好友", systemImage: "dot.radiowaves.left.and.right")
                }
                Button {
                    stats.toggleBookFinished(book: book)
                } label: {
                    Label(isFinished ? String(localized: "取消已听完标记") : String(localized: "标记为已听完"), systemImage: isFinished ? "checkmark.circle.badge.xmark" : "checkmark.seal.fill")
                }
                Divider()
                Button(role: .destructive) {
                    library.deleteBook(book)
                } label: {
                    Label("删除本地缓存", systemImage: "trash")
                }
            }
        }
    }

    @ViewBuilder
    private func coverView(_ book: BookManifest, width: CGFloat?, height: CGFloat, isFinished: Bool = false) -> some View {
        ShelfCoverThumbnail(book: book, library: library, width: width, height: height, isFinished: isFinished)
    }
}

/// 书架专用的异步解码封面图：先命缓存、后台降采样解码大图，滑屏不掉帧。
private struct ShelfCoverThumbnail: View {
    let book: BookManifest
    let library: BookLibraryStore
    let width: CGFloat?
    let height: CGFloat
    let isFinished: Bool

    @State private var loadedImage: UIImage?

    var body: some View {
        let displayImage = loadedImage ?? library.cachedCoverImage(for: book)
        let targetPx = max(200, Int(max(width ?? 220, height) * 2.2))

        Group {
            if let img = displayImage {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(
                        colors: [BrandPalette.oceanTeal, BrandPalette.oceanTeal.opacity(0.75)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    VStack(spacing: 8) {
                        Image(systemName: "headphones")
                            .font(.title2)
                            .foregroundStyle(.white.opacity(0.9))
                        Text(book.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 10)
                    }
                }
            }
        }
        .frame(width: width, height: height)
        .frame(maxWidth: width == nil ? .infinity : width)
        .clipShape(RoundedRectangle(cornerRadius: BrandPalette.coverRadius))
        .overlay(alignment: .topTrailing) {
            if isFinished {
                HStack(spacing: 3) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 10))
                    if width == nil {
                        Text("已听完")
                            .font(.system(size: 10, weight: .semibold))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, width == nil ? 7 : 5)
                .padding(.vertical, 4)
                .background(BrandPalette.clownfishOrange.opacity(0.92), in: Capsule())
                .padding(7)
                .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
            }
        }
        .shadow(color: .black.opacity(0.1), radius: 6, y: 3)
        .task(id: "\(book.bookId)|\(book.coverImage ?? "")|\(targetPx)") {
            if let cached = library.cachedCoverImage(for: book) {
                loadedImage = cached
                return
            }
            let thumb = await library.loadCoverThumbnailAsync(for: book, maxPixelSize: targetPx)
            if !Task.isCancelled {
                loadedImage = thumb
            }
        }
    }
}

extension BookManifest: Hashable {
    func hash(into hasher: inout Hasher) {
        hasher.combine(bookId)
    }
}
