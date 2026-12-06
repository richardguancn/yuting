import SwiftUI
import UIKit

struct LyricsPlayerView: View {
    let book: BookManifest
    @ObservedObject var library: BookLibraryStore
    @ObservedObject var player: AudioPlayerManager
    @ObservedObject var highlights: HighlightStore
    @ObservedObject var chapterCache: ReaderChapterCache
    let pageNavigator: ReaderPageNavigator
    let playbackScrollRequest: Int
    let theme: ReaderTheme
    var showPinyin: Bool = false
    var isChildMode: Bool = false
    let onQuickHighlight: (ChapterMeta, SentenceItem, HighlightColor) -> Void
    let onShareSentence: (ChapterMeta, SentenceItem) -> Void
    var onTapCharacter: ((CharacterTapPayload) -> Void)? = nil
    let onOpenSettings: () -> Void

    @State private var followPlayback = true
    @State private var playbackPositionVisible = true
    @State private var programmaticScrollGuardUntil: Date = .distantPast
    @State private var scrollGeneration = 0
    @State private var ambientCoverThumb: UIImage?

    private var isDark: Bool {
        theme == .night
    }

    private var chapters: [ChapterMeta] {
        player.chapters(for: book)
    }

    private var playbackPosition: BookReadingPosition? {
        guard player.currentBook?.bookId == book.bookId, let chapter = player.currentChapter else { return nil }
        let sentenceId = player.activeSentenceId
            ?? ChapterAlignment.findActiveSentence(in: player.flattenedSentences, atMs: player.currentMs)?.id
        return BookReadingPosition(chapterId: chapter.id, itemId: sentenceId)
    }

    private var shouldShowReturnButton: Bool {
        playbackPosition?.itemId != nil && (!followPlayback || !playbackPositionVisible)
    }

    var body: some View {
        ZStack {
            ambientBackground

            VStack(spacing: 0) {
                trackHeader
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .padding(.bottom, 8)

                lyricsScrollArea
            }
        }
        .task(id: "\(book.bookId)|\(book.coverImage ?? "")") {
            ambientCoverThumb = await library.loadCoverThumbnailAsync(for: book, maxPixelSize: 160)
        }
    }

    @ViewBuilder
    private var ambientBackground: some View {
        GeometryReader { geo in
            ZStack {
                if let thumb = ambientCoverThumb ?? library.cachedCoverImage(for: book) {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .blur(radius: 42)
                        .scaleEffect(1.2)
                        .clipped()
                } else {
                    LinearGradient(
                        colors: [
                            BrandPalette.oceanTeal.opacity(isDark ? 0.55 : 0.25),
                            BrandPalette.clownfishOrange.opacity(isDark ? 0.35 : 0.16)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }

                if isDark {
                    LinearGradient(
                        colors: [
                            Color(red: 0.06, green: 0.075, blue: 0.10).opacity(0.84),
                            Color(red: 0.05, green: 0.06, blue: 0.08).opacity(0.92)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                } else if theme == .parchment {
                    LinearGradient(
                        colors: [
                            Color(red: 0.96, green: 0.94, blue: 0.88).opacity(0.84),
                            Color(red: 0.95, green: 0.93, blue: 0.86).opacity(0.92)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                } else {
                    LinearGradient(
                        colors: [
                            Color(red: 0.985, green: 0.980, blue: 0.968).opacity(0.86),
                            Color(red: 0.965, green: 0.960, blue: 0.948).opacity(0.94)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            }
        }
        .ignoresSafeArea()
    }

    private var trackHeader: some View {
        HStack(spacing: 12) {
            BookCoverThumbnailView(
                book: book,
                library: library,
                width: 44,
                height: 58,
                cornerRadius: 8,
                placeholderIconSize: 18,
                placeholderOpacity: 0.22,
                showShadow: true
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(book.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.textColor)
                    .lineLimit(1)

                Text(player.currentChapter?.title ?? book.author)
                    .font(.caption)
                    .foregroundStyle(theme.secondaryTextColor)
                    .lineLimit(1)
            }

            Spacer()

            Button(action: onOpenSettings) {
                HStack(spacing: 4) {
                    Image(systemName: "gauge.with.needle")
                    Text(String(format: "%.2gx", player.playbackRate))
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    (isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.06)),
                    in: Capsule()
                )
                .foregroundStyle(theme.textColor)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            (isDark ? Color.white.opacity(0.06) : Color.white.opacity(0.55)),
            in: RoundedRectangle(cornerRadius: 14)
        )
    }

    private var lyricsScrollArea: some View {
        let chapters = self.chapters
        return ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                GeometryReader { geo in
                    let edgePadding = max(90, geo.size.height * 0.23)
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 20) {
                            Color.clear.frame(height: edgePadding)
                                .accessibilityHidden(true)

                            ForEach(chapters) { chapter in
                                Section {
                                    lyricChapter(chapter)
                                } header: {
                                    Text(chapter.title)
                                        .font(.headline.weight(.semibold))
                                        .foregroundStyle(theme.secondaryTextColor)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.top, 12)
                                        .accessibilityAddTraits(.isHeader)
                                        .readingBlock(at: BookReadingPosition(chapterId: chapter.id))
                                }
                            }

                            Color.clear.frame(height: edgePadding)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 24)
                        .background {
                            ReaderScrollViewBridge(navigator: pageNavigator) {
                                pauseFollowing()
                            }
                            .frame(width: 0, height: 0)
                            .accessibilityHidden(true)
                        }
                    }
                    .coordinateSpace(name: ReadingViewport.name)
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: .black, location: 0.10),
                                .init(color: .black, location: 0.88),
                                .init(color: .clear, location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 12).onChanged { value in
                            guard followPlayback, Date() >= programmaticScrollGuardUntil,
                                  value.startLocation.x > 32,
                                  abs(value.translation.height) > abs(value.translation.width) else { return }
                            pauseFollowing()
                        }
                    )
                    .onPreferenceChange(ReadingBlockFrames.self) { frames in
                        if let position = playbackPosition {
                            let isVisible = frames.contains {
                                $0.position == position && $0.maxY > 0 && $0.minY < geo.size.height
                            }
                            if playbackPositionVisible != isVisible {
                                playbackPositionVisible = isVisible
                            }
                        }
                    }
                    .onAppear {
                        scrollToPlayback(using: proxy, animated: false)
                    }
                    .onValueChange(of: playbackPosition) { _ in
                        scrollToPlayback(using: proxy, animated: true)
                    }
                    .onValueChange(of: playbackScrollRequest) { _ in
                        followPlayback = true
                        scrollToPlayback(using: proxy, animated: false)
                    }
                }

                if shouldShowReturnButton {
                    PlaybackFollowBanner {
                        followPlayback = true
                        scrollToPlayback(using: proxy, animated: true)
                    }
                    .padding(.trailing, 20)
                    .padding(.bottom, 16)
                }
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.82), value: shouldShowReturnButton)
        }
    }

    @ViewBuilder
    private func lyricChapter(_ chapter: ChapterMeta) -> some View {
        switch chapterCache.content(for: chapter) {
        case let .available(_, sentences) where !sentences.isEmpty:
            let chapterHighlights = highlights.highlights(bookId: book.bookId, chapterId: chapter.id)
            ForEach(sentences) { sentence in
                let position = BookReadingPosition(chapterId: chapter.id, itemId: sentence.id)
                let highlightColor = chapterHighlights.first { $0.sentenceId == sentence.id }?.color

                lyricRow(sentence, at: position, highlightColor: highlightColor)
                    .readingBlock(at: position)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        play(sentence, in: chapter.id)
                    }
                    .contextMenu {
                        Button {
                            onQuickHighlight(chapter, sentence, .coral)
                        } label: {
                            Label("珊瑚橙划线", systemImage: "highlighter")
                        }
                        Button {
                            onQuickHighlight(chapter, sentence, .teal)
                        } label: {
                            Label("深海青划线", systemImage: "highlighter")
                        }
                        Button {
                            onShareSentence(chapter, sentence)
                        } label: {
                            Label("生成金句分享卡", systemImage: "square.and.arrow.up")
                        }
                        Button {
                            UIPasteboard.general.string = sentence.displayText
                        } label: {
                            Label("复制本句", systemImage: "doc.on.doc")
                        }
                    }
            }
        case .available, .unavailable:
            Label("本章暂无可用的听读字幕", systemImage: "waveform.badge.exclamationmark")
                .font(.footnote)
                .foregroundStyle(theme.secondaryTextColor)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 12)
        case nil:
            Color.clear.frame(height: 60)
                .accessibilityHidden(true)
                .task(id: chapter.alignmentFile) {
                    await chapterCache.loadAsync(chapter, bookId: book.bookId, library: library)
                }
        }
    }

    @ViewBuilder
    private func lyricRow(_ sentence: SentenceItem, at position: BookReadingPosition, highlightColor: HighlightColor?) -> some View {
        let isActive = position == playbackPosition
        Group {
            if isActive {
                ActiveLyricRow(
                    bookId: book.bookId, bookTitle: book.title, chapterId: position.chapterId,
                    sentence: sentence, progress: player.progress, theme: theme,
                    showPinyin: showPinyin, isChildMode: isChildMode, highlightColor: highlightColor,
                    onTapSentence: { play($0, in: position.chapterId) },
                    onTapCharacter: { onTapCharacter?($0) }
                )
            } else {
                StaticLyricRow(
                    bookId: book.bookId, bookTitle: book.title, chapterId: position.chapterId,
                    sentence: sentence, theme: theme,
                    showPinyin: showPinyin, isChildMode: isChildMode, highlightColor: highlightColor,
                    onTapSentence: { play($0, in: position.chapterId) },
                    onTapCharacter: { onTapCharacter?($0) }
                )
                .equatable()
            }
        }
        .animation(.easeOut(duration: 0.22), value: isActive)
    }

    private func play(_ sentence: SentenceItem, in chapterId: String) {
        guard let chapter = chapters.first(where: { $0.id == chapterId }),
              library.isChapterDownloaded(bookId: book.bookId, chapter: chapter) else { return }
        followPlayback = true
        if player.currentBook?.bookId == book.bookId, player.currentChapter?.id == chapterId {
            player.seekToSentence(sentence, autoPlay: true)
        } else {
            player.openBook(book, chapterId: chapterId, startMs: sentence.startMs,
                            sentenceId: sentence.id, autoPlay: true)
        }
    }

    private func pauseFollowing() {
        followPlayback = false
        scrollGeneration &+= 1
        programmaticScrollGuardUntil = .distantPast
    }

    private func scrollToPlayback(using proxy: ScrollViewProxy, animated: Bool) {
        guard followPlayback, let target = playbackPosition else { return }
        if let chapter = chapters.first(where: { $0.id == target.chapterId }) {
            chapterCache.load(chapter, bookId: book.bookId, library: library)
        }
        scrollGeneration &+= 1
        let generation = scrollGeneration
        programmaticScrollGuardUntil = Date().addingTimeInterval(0.35)
        proxy.scrollTo(target, anchor: .center)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            guard generation == scrollGeneration, followPlayback, playbackPosition == target else { return }
            if animated {
                withAnimation(.easeOut(duration: 0.23)) { proxy.scrollTo(target, anchor: .center) }
            } else {
                proxy.scrollTo(target, anchor: .center)
            }
        }
    }
}

/// 非当前句静态低开销渲染。
private struct StaticLyricRow: View, Equatable {
    let bookId: String
    let bookTitle: String
    let chapterId: String
    let sentence: SentenceItem
    let theme: ReaderTheme
    let showPinyin: Bool
    let isChildMode: Bool
    let highlightColor: HighlightColor?
    let onTapSentence: (SentenceItem) -> Void
    let onTapCharacter: (CharacterTapPayload) -> Void

    static nonisolated func == (lhs: StaticLyricRow, rhs: StaticLyricRow) -> Bool {
        lhs.bookId == rhs.bookId
            && lhs.chapterId == rhs.chapterId
            && lhs.sentence == rhs.sentence
            && lhs.theme == rhs.theme
            && lhs.showPinyin == rhs.showPinyin
            && lhs.isChildMode == rhs.isChildMode
            && lhs.highlightColor == rhs.highlightColor
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let highlightColor {
                Circle()
                    .fill(highlightColor.swatchColor)
                    .frame(width: 6, height: 6)
            }
            if showPinyin || isChildMode {
                PinyinSentenceView(
                    bookId: bookId,
                    bookTitle: bookTitle,
                    chapterId: chapterId,
                    sentence: sentence,
                    isActive: false,
                    activeSpokenCharIndex: nil,
                    fontSize: isChildMode ? 22 : 18,
                    lineSpacing: isChildMode ? 12 : 8,
                    showPinyin: showPinyin,
                    isChildMode: isChildMode,
                    theme: theme,
                    textColorOverride: UIColor(theme.textColor.opacity(theme == .night ? 0.48 : 0.45)),
                    onTapSentence: onTapSentence,
                    onTapCharacter: onTapCharacter
                )
            } else {
                Text(sentence.displayText)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(theme.textColor.opacity(theme == .night ? 0.38 : 0.36))
                    .lineSpacing(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 4)
    }
}

/// 仅当前朗读句订阅高频进度模型，按句子起止时间戳进行逐字扫光着色。
private struct ActiveLyricRow: View {
    let bookId: String
    let bookTitle: String
    let chapterId: String
    let sentence: SentenceItem
    @ObservedObject var progress: PlaybackProgressModel
    let theme: ReaderTheme
    let showPinyin: Bool
    let isChildMode: Bool
    let highlightColor: HighlightColor?
    let onTapSentence: (SentenceItem) -> Void
    let onTapCharacter: (CharacterTapPayload) -> Void

    private var ratio: Double {
        let span = max(1, sentence.endMs - sentence.startMs)
        let elapsed = progress.currentMs - sentence.startMs
        return min(1.0, max(0.0, Double(elapsed) / Double(span)))
    }

    private var spokenCharIndex: Int? {
        let total = sentence.displayText.count
        guard total > 0 else { return nil }
        return min(total - 1, max(0, Int(floor(Double(total) * ratio))))
    }

    private var sweptText: AttributedString {
        let text = sentence.displayText
        var attributed = AttributedString(text)
        let totalChars = text.count
        guard totalChars > 0 else { return attributed }

        let activeColor = theme.textColor
        let pendingColor = theme.textColor.opacity(theme == .night ? 0.50 : 0.45)

        let spokenCount = min(totalChars, max(1, Int(ceil(Double(totalChars) * ratio))))
        let splitStrIdx = text.index(text.startIndex, offsetBy: spokenCount)

        if let splitAttrIdx = AttributedString.Index(splitStrIdx, within: attributed) {
            attributed[attributed.startIndex..<splitAttrIdx].foregroundColor = activeColor
            if splitAttrIdx < attributed.endIndex {
                attributed[splitAttrIdx..<attributed.endIndex].foregroundColor = pendingColor
            }
        } else {
            attributed.foregroundColor = activeColor
        }
        return attributed
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            RoundedRectangle(cornerRadius: 2)
                .fill(highlightColor?.swatchColor ?? BrandPalette.clownfishOrange)
                .frame(width: 3.5, height: 22)
                .offset(y: 3)

            if showPinyin || isChildMode {
                PinyinSentenceView(
                    bookId: bookId,
                    bookTitle: bookTitle,
                    chapterId: chapterId,
                    sentence: sentence,
                    isActive: true,
                    activeSpokenCharIndex: spokenCharIndex,
                    fontSize: isChildMode ? 28 : 23,
                    lineSpacing: isChildMode ? 14 : 10,
                    showPinyin: showPinyin,
                    isChildMode: isChildMode,
                    theme: theme,
                    textColorOverride: nil,
                    onTapSentence: onTapSentence,
                    onTapCharacter: onTapCharacter
                )
            } else {
                Text(sweptText)
                    .font(.system(size: 23, weight: .bold))
                    .lineSpacing(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .background(
            (theme == .night ? Color.white.opacity(0.08) : BrandPalette.clownfishOrange.opacity(0.09)),
            in: RoundedRectangle(cornerRadius: 14)
        )
        .animation(.easeOut(duration: 0.2), value: sentence.id)
    }
}
