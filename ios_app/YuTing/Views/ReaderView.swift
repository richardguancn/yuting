import Combine
import SwiftUI
import UIKit

struct ReaderJumpTarget: Equatable, Hashable {
    let chapterId: String
    let startMs: Int
    var sentenceId: String? = nil
}

enum ReaderDisplayMode: String, Hashable {
    case reading
    case lyrics
}

private struct ActiveTextSelection: Equatable {
    let chapterId: String
    let paragraph: ParagraphItem
    var charStart: Int
    var charEnd: Int
    var quoteText: String
    var audioStartMs: Int
    var sentenceId: String?
    var existingHighlightId: UUID?
}

struct ReaderView: View {
    let book: BookManifest
    @ObservedObject var library: BookLibraryStore
    @ObservedObject var settings: ReadingSettingsStore
    @ObservedObject var player: AudioPlayerManager
    @ObservedObject var highlights: HighlightStore
    @ObservedObject var stats: ReadingStatsStore
    @ObservedObject var vocabulary: VocabularyStore
    var initialJump: ReaderJumpTarget? = nil
    var initialMode: ReaderDisplayMode = .reading

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var chapterCache = ReaderChapterCache()
    @State private var displayMode: ReaderDisplayMode
    @State private var showDirectory = false
    @State private var showSettings = false
    @State private var showSearchSheet = false
    @State private var showVocabularySheet = false
    @State private var openedIllustration: ParagraphItem?
    @State private var tappedCharacter: CharacterTapPayload?
    @State private var wasPlayingBeforeCard = false
    @State private var followPlayback = true
    @State private var pageNavigator = ReaderPageNavigator()
    @State private var readingPosition: BookReadingPosition?
    @State private var requestedReadingPosition: BookReadingPosition?
    @State private var playbackParagraphVisible = true
    @State private var readerInitialized = false
    @State private var scrollGeneration = 0
    @State private var programmaticScrollGuardUntil: Date = .distantPast
    @State private var scrollToActiveTrigger = 0

    @State private var activeSelection: ActiveTextSelection?
    @State private var shareHighlight: BookHighlight?
    @State private var noteDraft: String = ""
    @State private var showNoteEditor = false
    @State private var toastMessage: String?

    init(
        book: BookManifest,
        library: BookLibraryStore,
        settings: ReadingSettingsStore,
        player: AudioPlayerManager,
        highlights: HighlightStore,
        stats: ReadingStatsStore,
        vocabulary: VocabularyStore,
        initialJump: ReaderJumpTarget? = nil,
        initialMode: ReaderDisplayMode = .reading
    ) {
        self.book = book
        self.library = library
        self.settings = settings
        self.player = player
        self.highlights = highlights
        self.stats = stats
        self.vocabulary = vocabulary
        self.initialJump = initialJump
        self.initialMode = initialMode
        self._displayMode = State(initialValue: initialMode)
    }

    private var currentBookManifest: BookManifest {
        library.books.first(where: { $0.bookId == book.bookId }) ?? book
    }

    private var readingChapters: [ChapterMeta] {
        player.chapters(for: currentBookManifest)
    }

    private var visibleChapterId: String? {
        if displayMode == .reading, let readingPosition {
            return readingPosition.chapterId
        }
        return player.currentBook?.bookId == book.bookId ? player.currentChapter?.id : nil
    }

    private func voiceOption(_ id: String, label: String, chapters: [ChapterMeta]) -> some View {
        let book = currentBookManifest
        let currentChapterId = player.currentChapter?.id
        let canPlay = chapters.contains {
            $0.id == currentChapterId && library.isChapterDownloaded(bookId: book.bookId, chapter: $0)
        }
        let title = currentChapterId == nil || canPlay ? label : "\(label)（本章无音频）"
        return Button {
            guard player.selectedVoice(for: book) != id else { return }
            player.selectVoice(id, for: book)
            scrollToActiveTrigger &+= 1
            if currentChapterId != nil && !canPlay {
                showToast("本章暂无「\(label)」音频")
            } else {
                showToast("已切换到「\(label)」")
            }
        } label: {
            if player.selectedVoice(for: book) == id {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private var readerMoreMenu: some View {
        let book = currentBookManifest
        let versions = library.downloadedVoiceVersions(for: book)

        return Menu {
            if settings.isChildModeEnabled {
                Button {
                    settings.showPinyin.toggle()
                    showToast(settings.showPinyin ? "已开启拼音" : "已关闭拼音")
                } label: {
                    Label(settings.showPinyin ? "关闭拼音" : "显示拼音", systemImage: "textformat")
                }

                Button {
                    showVocabularySheet = true
                } label: {
                    Label("生字本", systemImage: "character.book.closed.zh")
                }
            } else {
                Button {
                    showSearchSheet = true
                } label: {
                    Label("搜索本书内容", systemImage: "magnifyingglass")
                }
            }

            if !versions.isEmpty {
                Menu {
                    voiceOption(BookManifest.originalVoiceId, label: book.originalVoiceLabel, chapters: book.chapters)
                    ForEach(versions) { version in
                        voiceOption(version.id, label: version.label, chapters: version.chapters)
                    }
                } label: {
                    Label("朗读音色", systemImage: "waveform")
                }
                .accessibilityValue(versions.first { $0.id == player.selectedVoice(for: book) }?.label
                                    ?? book.originalVoiceLabel)
            }

            Button {
                showSettings = true
            } label: {
                Label("播放与阅读设置", systemImage: "slider.horizontal.3")
            }

            Divider()

            Button {
                pageNavigator.turn(.previous)
            } label: {
                Label("上一页", systemImage: "chevron.left")
            }
            Button {
                pageNavigator.turn(.next)
            } label: {
                Label("下一页", systemImage: "chevron.right")
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("播放与阅读更多操作")
    }

    private var effectiveTheme: ReaderTheme {
        if settings.isChildModeEnabled && settings.theme == .system && systemColorScheme == .light {
            return .parchment
        }
        return settings.theme.resolved(for: systemColorScheme)
    }

    private var effectiveFontSize: Double {
        settings.isChildModeEnabled ? settings.childFontSize : settings.fontSize
    }

    private var effectiveLineSpacing: Double {
        settings.isChildModeEnabled ? max(settings.lineSpacing, 12) : settings.lineSpacing
    }

    private var usePinyinLayout: Bool {
        settings.showPinyin || settings.isChildModeEnabled
    }

    private var resolvedActiveSentenceId: String? {
        if let activeId = player.activeSentenceId {
            return activeId
        }
        return ChapterAlignment.findActiveSentence(in: player.flattenedSentences, atMs: player.currentMs)?.id
    }

    private var playbackParagraph: BookReadingPosition? {
        guard let activeId = resolvedActiveSentenceId,
              player.currentBook?.bookId == book.bookId,
              let alignment = player.alignment,
              let paragraph = alignment.paragraphs.first(where: { p in p.sentences.contains(where: { $0.id == activeId }) }) else {
            return nil
        }
        return BookReadingPosition(chapterId: alignment.chapterId, itemId: paragraph.id)
    }

    private var activeSentenceObject: SentenceItem? {
        guard let activeId = resolvedActiveSentenceId else { return nil }
        return player.flattenedSentences.first(where: { $0.id == activeId })
    }

    private var shouldShowReturnButton: Bool {
        guard displayMode == .reading,
              activeSelection == nil,
              player.isPlaying || (player.currentChapter?.durationMs ?? 0) > 0,
              playbackParagraph != nil else {
            return false
        }
        return !followPlayback || !playbackParagraphVisible
    }

    private var editingHighlight: BookHighlight? {
        guard let id = activeSelection?.existingHighlightId else { return nil }
        return highlights.highlights.first(where: { $0.id == id })
    }

    var body: some View {
        ZStack(alignment: .top) {
            if displayMode == .lyrics {
                LyricsPlayerView(
                    book: currentBookManifest,
                    library: library,
                    player: player,
                    highlights: highlights,
                    chapterCache: chapterCache,
                    pageNavigator: pageNavigator,
                    playbackScrollRequest: scrollToActiveTrigger,
                    theme: effectiveTheme,
                    showPinyin: settings.showPinyin,
                    isChildMode: settings.isChildModeEnabled,
                    onQuickHighlight: { chapter, sentence, color in
                        if saveSentenceHighlight(sentence, chapter: chapter, color: color) != nil {
                            showToast("已用\(color.displayName)划线")
                        }
                    },
                    onShareSentence: { chapter, sentence in
                        if let saved = saveSentenceHighlight(sentence, chapter: chapter, color: .coral) {
                            shareHighlight = saved
                        }
                    },
                    onTapCharacter: { payload in
                        openCharacterCard(payload)
                    },
                    onOpenSettings: {
                        showSettings = true
                    }
                )
            } else {
                readingModeBody
            }

            VStack(spacing: 8) {
                if let finished = player.recentlyFinishedBook, finished.bookId == currentBookManifest.bookId {
                    finishedBanner(book: finished)
                }
                if let toastMessage {
                    Text(toastMessage)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.top, 10)
            .padding(.horizontal, 16)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let chapter = player.currentChapter,
               player.currentBook?.bookId == book.bookId,
               library.isChapterDownloaded(bookId: book.bookId, chapter: chapter) {
                if settings.isChildModeEnabled {
                    childBottomPlayerDeck
                } else {
                    bottomPlayerDeck
                }
            } else if let seconds = player.sleepRemainingSeconds {
                SleepTimerCountdown(seconds: seconds)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                    .background(.regularMaterial)
            }
        }
        .navigationTitle(readingChapters.first(where: { $0.id == visibleChapterId })?.title ?? currentBookManifest.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("阅读模式", selection: $displayMode) {
                    Text("正文").tag(ReaderDisplayMode.reading)
                    Text("听读").tag(ReaderDisplayMode.lyrics)
                }
                .pickerStyle(.segmented)
                .frame(width: 128)
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    showDirectory = true
                } label: {
                    Image(systemName: "list.bullet")
                }
                .accessibilityLabel("目录与本书划线")

                readerMoreMenu
            }
        }
        .preferredColorScheme(settings.theme.preferredColorScheme)
        .onAppear {
            if !readerInitialized, let jump = initialJump {
                followPlayback = true
                player.openBook(currentBookManifest, chapterId: jump.chapterId, startMs: jump.startMs,
                                sentenceId: jump.sentenceId, autoPlay: false)
                if displayMode == .reading, let sentenceId = jump.sentenceId,
                   let chapter = player.currentChapter,
                   !library.isChapterDownloaded(bookId: book.bookId, chapter: chapter),
                   let paragraph = player.alignment?.paragraphs.first(where: { $0.sentences.contains(where: { $0.id == sentenceId }) }) {
                    requestedReadingPosition = BookReadingPosition(chapterId: chapter.id, itemId: paragraph.id)
                }
            } else {
                player.openBook(currentBookManifest, autoPlay: false)
                if !readerInitialized, displayMode == .reading, !player.isPlaying,
                   let saved = settings.readingPosition(for: book.bookId) {
                    requestedReadingPosition = saved
                }
            }
            readerInitialized = true
            scrollToActiveTrigger &+= 1
            if let align = player.alignment, usePinyinLayout {
                PinyinService.shared.preheat(alignment: align)
            }
        }
        .onReceive(player.$alignment) { alignment in
            if player.currentBook?.bookId == book.bookId,
               let chapter = player.currentChapter,
               let alignment, alignment.chapterId == chapter.id {
                chapterCache.store(alignment, for: chapter)
            }
        }
        .onReceive(library.$books.dropFirst()) { _ in
            chapterCache.retryUnavailable()
        }
        .onValueChange(of: player.alignment?.chapterId) { _ in
            if let align = player.alignment, usePinyinLayout {
                PinyinService.shared.preheat(alignment: align)
            }
        }
        .onValueChange(of: settings.showPinyin) { enabled in
            if enabled, let align = player.alignment {
                PinyinService.shared.preheat(alignment: align)
            }
        }
        .onDisappear {
            saveReadingPosition()
            player.flushProgressToUI()
            CharacterSpeechService.shared.stop()
        }
        .onValueChange(of: scenePhase) { phase in
            if phase != .active { saveReadingPosition() }
        }
        .sheet(isPresented: $showSearchSheet) {
            BookSearchView(
                scope: .singleBook(book: currentBookManifest, currentChapterId: visibleChapterId),
                library: library,
                onSelectBook: { _ in },
                onSelectHit: { _, hit in
                    followPlayback = true
                    player.openBook(currentBookManifest, chapterId: hit.chapterId, startMs: hit.audioStartMs,
                                    sentenceId: hit.sentenceId, autoPlay: false)
                    if displayMode == .reading, let chapter = player.currentChapter,
                       !library.isChapterDownloaded(bookId: book.bookId, chapter: chapter) {
                        requestedReadingPosition = BookReadingPosition(chapterId: hit.chapterId, itemId: hit.paragraphId)
                    }
                    scrollToActiveTrigger &+= 1
                    showToast("已定位到「\(hit.chapterTitle)」")
                }
            )
        }
        .sheet(isPresented: $showDirectory) {
            ChapterDrawerView(
                book: currentBookManifest,
                currentChapterId: visibleChapterId,
                library: library,
                stats: stats,
                highlights: highlights,
                isChildMode: settings.isChildModeEnabled,
                playbackChapters: player.chapters(for: currentBookManifest),
                onSelect: { chosen in
                    followPlayback = true
                    player.loadChapter(book: currentBookManifest, chapter: chosen, startMs: 0, autoPlay: true)
                    scrollToActiveTrigger &+= 1
                },
                onSelectHighlight: { item in
                    followPlayback = true
                    player.openBook(currentBookManifest, chapterId: item.chapterId, startMs: item.audioStartMs,
                                    sentenceId: item.sentenceId, autoPlay: true)
                    if displayMode == .reading, let chapter = player.currentChapter,
                       !library.isChapterDownloaded(bookId: book.bookId, chapter: chapter) {
                        requestedReadingPosition = BookReadingPosition(chapterId: item.chapterId, itemId: item.paragraphId)
                    }
                    scrollToActiveTrigger &+= 1
                },
                onShareHighlight: { item in
                    showDirectory = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        shareHighlight = item
                    }
                }
            )
        }
        .sheet(item: $tappedCharacter, onDismiss: {
            CharacterSpeechService.shared.stop()
            if wasPlayingBeforeCard {
                wasPlayingBeforeCard = false
                player.play()
            }
        }) { payload in
            CharacterDetailSheet(
                payload: payload,
                vocabulary: vocabulary,
                onPlayFromSentence: { targetSentence in
                    wasPlayingBeforeCard = false
                    playSentence(targetSentence, in: payload.chapterId)
                }
            )
        }
        .sheet(isPresented: $showVocabularySheet) {
            AppNavigationView {
                VocabularyBookView(vocabulary: vocabulary) { savedChar in
                    showVocabularySheet = false
                    followPlayback = true
                    player.openBook(currentBookManifest, chapterId: savedChar.chapterId, startMs: savedChar.audioStartMs, autoPlay: true)
                    scrollToActiveTrigger &+= 1
                }
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("关闭") { showVocabularySheet = false }
                    }
                }
            }
        }
        .sheet(isPresented: $showSettings) {
            ReaderSettingsSheet(settings: settings, player: player)
                .appSheetHeight(allowsLarge: true)
        }
        .sheet(item: $openedIllustration) { paragraph in
            if let file = paragraph.imageFile, let image = library.illustration(bookId: currentBookManifest.bookId, file: file) {
                BookIllustrationSheet(image: image, title: illustrationTitle(paragraph))
            }
        }
        .sheet(item: $shareHighlight) { item in
            HighlightShareSheet(
                highlight: item,
                coverImage: library.coverImage(for: currentBookManifest)
            )
        }
        .sheet(isPresented: $showNoteEditor) {
            noteEditorSheet
        }
    }

    private var playbackPosition: BookReadingPosition? {
        guard player.currentBook?.bookId == book.bookId, let chapter = player.currentChapter else { return nil }
        return playbackParagraph ?? BookReadingPosition(chapterId: chapter.id)
    }

    private var readingModeBody: some View {
        let chapters = readingChapters
        return ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(chapters) { chapter in
                            Section {
                                readingChapter(chapter)
                            } header: {
                                chapterHeading(chapter, isFirst: chapter.id == chapters.first?.id)
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 12)
                    .padding(.bottom, activeSelection != nil ? 120 : 28)
                    .background {
                        ReaderScrollViewBridge(navigator: pageNavigator, canTurn: activeSelection == nil) {
                            pauseFollowing()
                        }
                        .frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                    }
                }
                .coordinateSpace(name: ReadingViewport.name)
                .background(effectiveTheme.backgroundColor.ignoresSafeArea())
                .simultaneousGesture(
                    DragGesture(minimumDistance: 12).onChanged { value in
                        guard followPlayback, Date() >= programmaticScrollGuardUntil,
                              value.startLocation.x > 32,
                              abs(value.translation.height) > abs(value.translation.width) else { return }
                        pauseFollowing()
                    }
                )
                .onPreferenceChange(ReadingBlockFrames.self, perform: updateReadingPosition)
                .onAppear {
                    guard readerInitialized else { return }
                    if !followPlayback, let readingPosition {
                        requestedReadingPosition = readingPosition
                    }
                    applyReadingScroll(proxy, animated: false)
                }
                .onValueChange(of: playbackPosition) { _ in
                    guard readerInitialized, followPlayback, requestedReadingPosition == nil else { return }
                    applyReadingScroll(proxy, animated: true)
                }
                .onValueChange(of: scrollToActiveTrigger) { _ in
                    applyReadingScroll(proxy, animated: false)
                }

                if shouldShowReturnButton, let target = playbackPosition {
                    Button {
                        followPlayback = true
                        scrollReader(proxy, to: target, anchor: .center, animated: true)
                    } label: {
                        Label("回到正在听", systemImage: "location.fill")
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(BrandPalette.clownfishOrange, in: Capsule())
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 18)
                    .padding(.bottom, 14)
                }

                if let selection = activeSelection {
                    selectionActionBar(selection)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                        .frame(maxWidth: .infinity)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
    }

    private func chapterHeading(_ chapter: ChapterMeta, isFirst: Bool) -> some View {
        Text(chapter.title)
            .font(.headline.weight(.semibold))
            .foregroundStyle(effectiveTheme.textColor)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, isFirst ? 4 : 28)
            .padding(.bottom, 12)
            .accessibilityAddTraits(.isHeader)
            .readingBlock(at: BookReadingPosition(chapterId: chapter.id))
    }

    @ViewBuilder
    private func readingChapter(_ chapter: ChapterMeta) -> some View {
        switch chapterCache.content(for: chapter) {
        case let .available(alignment, _):
            let chapterHighlights = highlights.highlights.filter {
                $0.bookId == book.bookId && $0.chapterId == chapter.id
            }
            ForEach(alignment.paragraphs) { paragraph in
                readingParagraph(paragraph, chapterId: chapter.id, chapterHighlights: chapterHighlights)
                    .readingBlock(at: BookReadingPosition(chapterId: chapter.id, itemId: paragraph.id))
            }
        case .unavailable:
            Label("本章正文尚未下载或无法读取", systemImage: "book.closed")
                .font(.footnote)
                .foregroundStyle(effectiveTheme.secondaryTextColor)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 24)
        case nil:
            Color.clear.frame(height: 60)
                .accessibilityHidden(true)
                .task {
                    chapterCache.load(chapter, bookId: book.bookId, library: library)
                }
        }
    }

    @ViewBuilder
    private func readingParagraph(_ paragraph: ParagraphItem, chapterId: String, chapterHighlights: [BookHighlight]) -> some View {
        let activeSentenceId = player.alignment?.chapterId == chapterId && player.currentBook?.bookId == book.bookId
            ? resolvedActiveSentenceId : nil
        if let imageFile = paragraph.imageFile {
            illustrationBlock(paragraph, file: imageFile)
        } else if paragraph.sentences.isEmpty {
            Text(paragraph.displayText)
                .font(.system(size: effectiveFontSize))
                .foregroundStyle(effectiveTheme.textColor)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if usePinyinLayout {
            let isActiveParagraph = activeSentenceId.map { id in
                paragraph.sentences.contains(where: { $0.id == id })
            } ?? false
            Group {
                if settings.isChildModeEnabled && isActiveParagraph {
                    ChildActivePinyinParagraphWrapper(
                        bookId: currentBookManifest.bookId,
                        bookTitle: currentBookManifest.title,
                        chapterId: chapterId,
                        paragraph: paragraph,
                        activeSentence: activeSentenceObject,
                        progress: player.progress,
                        fontSize: effectiveFontSize,
                        lineSpacing: effectiveLineSpacing,
                        showPinyin: settings.showPinyin,
                        isChildMode: true,
                        theme: effectiveTheme,
                        onTapSentence: { hit in
                            playSentence(hit, in: chapterId)
                        },
                        onTapCharacter: { payload in
                            openCharacterCard(payload)
                        }
                    )
                } else {
                    PinyinParagraphView(
                        bookId: currentBookManifest.bookId,
                        bookTitle: currentBookManifest.title,
                        chapterId: chapterId,
                        paragraph: paragraph,
                        activeSentenceId: activeSentenceId,
                        activeSpokenCharIndex: nil,
                        fontSize: effectiveFontSize,
                        lineSpacing: effectiveLineSpacing,
                        showPinyin: settings.showPinyin,
                        isChildMode: settings.isChildModeEnabled,
                        theme: effectiveTheme,
                        onTapSentence: { hit in
                            playSentence(hit, in: chapterId)
                        },
                        onTapCharacter: { payload in
                            openCharacterCard(payload)
                        }
                    )
                    .equatable()
                }
            }
        } else {
            let pHighlights = chapterHighlights.filter { $0.paragraphId == paragraph.id }
            let selectionRange: NSRange? = {
                guard let sel = activeSelection,
                      sel.chapterId == chapterId,
                      sel.paragraph.id == paragraph.id,
                      sel.existingHighlightId == nil else {
                    return nil
                }
                return NSRange(location: sel.charStart, length: max(1, sel.charEnd - sel.charStart))
            }()

            ParagraphBlockView(
                chapterId: chapterId,
                paragraph: paragraph,
                activeSentenceId: activeSentenceId,
                paragraphHighlights: pHighlights,
                activeSelectionRange: selectionRange,
                fontSize: settings.fontSize,
                lineSpacing: settings.lineSpacing,
                theme: effectiveTheme,
                onTapSentence: { hit in
                    if activeSelection != nil {
                        activeSelection = nil
                        return
                    }
                    playSentence(hit, in: chapterId)
                },
                onTapHighlight: { item in
                    activeSelection = ActiveTextSelection(
                        chapterId: chapterId,
                        paragraph: paragraph,
                        charStart: item.charStart,
                        charEnd: item.charEnd,
                        quoteText: item.quoteText,
                        audioStartMs: item.audioStartMs,
                        sentenceId: item.sentenceId,
                        existingHighlightId: item.id
                    )
                },
                onSelectRange: { range, text, sentence in
                    pauseFollowing()
                    activeSelection = ActiveTextSelection(
                        chapterId: chapterId,
                        paragraph: paragraph,
                        charStart: range.location,
                        charEnd: range.location + range.length,
                        quoteText: text,
                        audioStartMs: sentence?.startMs ?? 0,
                        sentenceId: sentence?.id,
                        existingHighlightId: nil
                    )
                },
                onDismissSelection: {
                    activeSelection = nil
                }
            )
            .equatable()
        }
    }

    private func pauseFollowing() {
        followPlayback = false
        requestedReadingPosition = nil
        scrollGeneration &+= 1
        programmaticScrollGuardUntil = .distantPast
    }

    private func updateReadingPosition(_ frames: [ReadingBlockFrame]) {
        guard readerInitialized else { return }
        let height = pageNavigator.scrollView?.bounds.height ?? .greatestFiniteMagnitude
        let visible = frames.filter { $0.maxY > 0 && $0.minY < height }
        if let playbackParagraph {
            let isVisible = visible.contains { $0.position == playbackParagraph }
            if playbackParagraphVisible != isVisible {
                playbackParagraphVisible = isVisible
            }
        }
        guard Date() >= programmaticScrollGuardUntil,
              let leading = visible.filter({ $0.maxY > 18 }).min(by: { $0.minY < $1.minY }) ?? visible.first else { return }
        if readingPosition != leading.position {
            readingPosition = leading.position
        }
    }

    private func applyReadingScroll(_ proxy: ScrollViewProxy, animated: Bool) {
        if let requested = requestedReadingPosition {
            requestedReadingPosition = nil
            if let chapter = readingChapters.first(where: { $0.id == requested.chapterId }) {
                chapterCache.load(chapter, bookId: book.bookId, library: library)
                let target: BookReadingPosition
                if case let .available(alignment, _) = chapterCache.content(for: chapter),
                   alignment.paragraphs.contains(where: { $0.id == requested.itemId }) {
                    target = requested
                } else {
                    target = BookReadingPosition(chapterId: chapter.id)
                }
                followPlayback = false
                scrollReader(proxy, to: target, anchor: .top, animated: false)
                return
            }
        }

        guard followPlayback, let position = playbackPosition else { return }
        let target = player.currentMs == 0 && !player.isPlaying
            ? BookReadingPosition(chapterId: position.chapterId) : position
        scrollReader(proxy, to: target, anchor: target.itemId == nil ? .top : .center, animated: animated)
    }

    private func scrollReader(_ proxy: ScrollViewProxy, to target: BookReadingPosition, anchor: UnitPoint, animated: Bool) {
        if let chapter = readingChapters.first(where: { $0.id == target.chapterId }) {
            chapterCache.load(chapter, bookId: book.bookId, library: library)
        }
        scrollGeneration &+= 1
        let generation = scrollGeneration
        programmaticScrollGuardUntil = Date().addingTimeInterval(0.32)
        readingPosition = target
        proxy.scrollTo(target, anchor: anchor)

        // LazyVStack 实际测量目标段落后再校正位置。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            guard generation == scrollGeneration, displayMode == .reading else { return }
            if animated {
                withAnimation(.easeOut(duration: 0.22)) { proxy.scrollTo(target, anchor: anchor) }
            } else {
                proxy.scrollTo(target, anchor: anchor)
            }
        }
    }

    private func saveReadingPosition() {
        if let readingPosition {
            settings.saveReadingPosition(readingPosition, for: book.bookId)
        }
    }

    private func playSentence(_ sentence: SentenceItem, in chapterId: String) {
        guard let chapter = readingChapters.first(where: { $0.id == chapterId }),
              library.isChapterDownloaded(bookId: book.bookId, chapter: chapter) else { return }
        followPlayback = true
        if player.currentBook?.bookId == book.bookId, player.currentChapter?.id == chapterId {
            player.seekToSentence(sentence, autoPlay: true)
        } else {
            player.openBook(currentBookManifest, chapterId: chapterId, startMs: sentence.startMs,
                            sentenceId: sentence.id, autoPlay: true)
        }
        scrollToActiveTrigger &+= 1
    }

    private func illustrationTitle(_ paragraph: ParagraphItem) -> String {
        if let page = paragraph.pdfPage { return "第 \(page) 页原图" }
        return paragraph.imageAlt.flatMap { $0.isEmpty ? nil : $0 } ?? "插图"
    }

    @ViewBuilder
    private func illustrationBlock(_ paragraph: ParagraphItem, file: String) -> some View {
        if let image = library.illustration(bookId: currentBookManifest.bookId, file: file) {
            Button {
                openedIllustration = paragraph
            } label: {
                if paragraph.pdfPage != nil {
                    Label(illustrationTitle(paragraph), systemImage: "doc.richtext")
                        .font(.subheadline)
                        .foregroundStyle(effectiveTheme.textColor)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(effectiveTheme.secondaryTextColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                } else {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: 560)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(illustrationTitle(paragraph))
        } else {
            Label("\(illustrationTitle(paragraph))未下载", systemImage: "photo")
                .foregroundStyle(effectiveTheme.secondaryTextColor)
        }
    }

    @discardableResult
    private func saveSentenceHighlight(_ sentence: SentenceItem, chapter: ChapterMeta, color: HighlightColor) -> BookHighlight? {
        guard case let .available(alignment, _) = chapterCache.content(for: chapter),
              let paragraph = alignment.paragraphs.first(where: { p in p.sentences.contains(where: { $0.id == sentence.id }) }) else {
            return nil
        }

        var cursor = 0
        var targetStart = 0
        var targetEnd = (sentence.displayText as NSString).length
        for (idx, item) in paragraph.sentences.enumerated() {
            let len = (item.displayText as NSString).length
            if item.id == sentence.id {
                targetStart = cursor
                targetEnd = cursor + len
                break
            }
            cursor += len
            if idx + 1 < paragraph.sentences.count {
                cursor += 1
            }
        }

        return highlights.addHighlight(
            book: currentBookManifest,
            chapter: chapter,
            paragraphId: paragraph.id,
            sentenceId: sentence.id,
            charStart: targetStart,
            charEnd: targetEnd,
            quoteText: sentence.displayText,
            note: nil,
            color: color,
            audioStartMs: sentence.startMs
        )
    }

    // MARK: - 完读庆祝横幅

    private func finishedBanner(book: BookManifest) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.seal.fill")
                .font(.title3)
                .foregroundStyle(BrandPalette.clownfishOrange)

            VStack(alignment: .leading, spacing: 2) {
                Text("已听完《\(book.title)》")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text("已自动记入你的听书统计与完读标记")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("知道了") {
                withAnimation {
                    player.recentlyFinishedBook = nil
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(BrandPalette.clownfishOrange)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
    }

    // MARK: - 划线浮动操作条

    private func selectionActionBar(_ selection: ActiveTextSelection) -> some View {
        let existing = editingHighlight
        let currentColor = existing?.color

        return VStack(spacing: 10) {
            HStack(spacing: 12) {
                ForEach(HighlightColor.allCases) { color in
                    let isChosen = currentColor == color
                    Button {
                        applyColor(color, to: selection)
                    } label: {
                        Circle()
                            .fill(color.swatchColor)
                            .frame(width: 24, height: 24)
                            .overlay(
                                Circle()
                                    .stroke(.white, lineWidth: isChosen ? 2 : 0)
                            )
                            .overlay(
                                Circle()
                                    .stroke(color.swatchColor, lineWidth: isChosen ? 2 : 0)
                                    .padding(-2)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("使用\(color.displayName)划线")
                }

                Spacer()

                if existing == nil {
                    Text("拖动水滴手柄可微调范围")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        activeSelection = nil
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            Divider()

            HStack(spacing: 0) {
                actionButton(title: "分享卡片", icon: "square.and.arrow.up", tint: BrandPalette.clownfishOrange) {
                    let saved = ensureHighlightSaved(selection, defaultColor: currentColor ?? .coral)
                    activeSelection = nil
                    if let saved {
                        shareHighlight = saved
                    }
                }

                actionButton(title: existing?.note?.isEmpty == false ? "改想法" : "写想法", icon: "pencil.line") {
                    noteDraft = existing?.note ?? ""
                    showNoteEditor = true
                }

                actionButton(title: "复制", icon: "doc.on.doc") {
                    UIPasteboard.general.string = selection.quoteText
                    activeSelection = nil
                    showToast("已复制到剪贴板")
                }

                if existing != nil {
                    actionButton(title: "听此处", icon: "play.circle") {
                        followPlayback = true
                        player.openBook(currentBookManifest, chapterId: selection.chapterId, startMs: selection.audioStartMs,
                                        sentenceId: selection.sentenceId, autoPlay: true)
                        activeSelection = nil
                        scrollToActiveTrigger &+= 1
                    }

                    actionButton(title: "删除", icon: "trash", tint: .red) {
                        if let id = existing?.id {
                            highlights.delete(id: id)
                        }
                        activeSelection = nil
                        showToast("已取消划线")
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.16), radius: 14, y: 5)
    }

    private func actionButton(title: String, icon: String, tint: Color = .primary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.subheadline)
                Text(title)
                    .font(.caption2.weight(.medium))
            }
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
    }

    private func applyColor(_ color: HighlightColor, to selection: ActiveTextSelection) {
        if let existingId = selection.existingHighlightId {
            highlights.updateColor(id: existingId, color: color)
            activeSelection = nil
            showToast("已更新划线颜色")
        } else if ensureHighlightSaved(selection, defaultColor: color) != nil {
            activeSelection = nil
            showToast("已添加划线")
        }
    }

    @discardableResult
    private func ensureHighlightSaved(_ selection: ActiveTextSelection, defaultColor: HighlightColor) -> BookHighlight? {
        if let id = selection.existingHighlightId,
           let existing = highlights.highlights.first(where: { $0.id == id }) {
            return existing
        }
        guard let chapter = currentBookManifest.chapters.first(where: { $0.id == selection.chapterId })
            ?? player.currentChapter else {
            return nil
        }
        let saved = highlights.addHighlight(
            book: currentBookManifest,
            chapter: chapter,
            paragraphId: selection.paragraph.id,
            sentenceId: selection.sentenceId,
            charStart: selection.charStart,
            charEnd: selection.charEnd,
            quoteText: selection.quoteText,
            note: nil,
            color: defaultColor,
            audioStartMs: selection.audioStartMs
        )
        return saved
    }

    private var noteEditorSheet: some View {
        AppNavigationView {
            VStack(alignment: .leading, spacing: 14) {
                if let sel = activeSelection {
                    Text(sel.quoteText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                }

                TextEditor(text: $noteDraft)
                    .padding(8)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                    .frame(minHeight: 140)

                Spacer()
            }
            .padding(16)
            .navigationTitle("记录想法")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { showNoteEditor = false }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        if let sel = activeSelection,
                           let saved = ensureHighlightSaved(sel, defaultColor: editingHighlight?.color ?? .coral) {
                            highlights.updateNote(id: saved.id, note: noteDraft)
                            activeSelection = nil
                            showToast("想法已保存")
                        }
                        showNoteEditor = false
                    } label: {
                        Text("保存").fontWeight(.semibold)
                    }
                }
            }
        }
        .appSheetHeight(allowsLarge: false)
    }

    private func openCharacterCard(_ payload: CharacterTapPayload) {
        if player.isPlaying {
            wasPlayingBeforeCard = true
            player.pause()
        } else {
            wasPlayingBeforeCard = false
        }
        tappedCharacter = payload
    }

    private func showToast(_ text: String) {
        withAnimation {
            toastMessage = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            withAnimation {
                if toastMessage == text {
                    toastMessage = nil
                }
            }
        }
    }

    // MARK: - 底部播放器控制条

    private var bottomPlayerDeck: some View {
        VStack(spacing: 10) {
            if displayMode == .reading, let sentence = activeSentenceObject {
                Button {
                    if shouldShowReturnButton {
                        followPlayback = true
                        scrollToActiveTrigger &+= 1
                    } else {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            displayMode = .lyrics
                        }
                    }
                } label: {
                    PlayerInlineSubtitleBar(sentence: sentence, progress: player.progress)
                }
                .buttonStyle(.plain)
            }

            PlaybackProgressBarView(
                progress: player.progress,
                sleepRemainingSeconds: player.sleepRemainingSeconds,
                onSeek: { targetMs in
                    followPlayback = true
                    player.seek(toMs: targetMs)
                }
            )

            HStack {
                Button {
                    followPlayback = true
                    _ = player.playPreviousChapter()
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 40, height: 40)
                }

                Spacer()

                Button {
                    player.skip(seconds: -15)
                } label: {
                    Image(systemName: "gobackward.15")
                        .font(.title3)
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                }

                Spacer()

                Button {
                    player.togglePlayPause()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .foregroundStyle(.white)
                        .frame(width: 50, height: 50)
                        .background(BrandPalette.clownfishOrange, in: Circle())
                }

                Spacer()

                Button {
                    player.skip(seconds: 15)
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.title3)
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                }

                Spacer()

                Button {
                    followPlayback = true
                    _ = player.playNextChapter()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 40, height: 40)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .background(.regularMaterial)
        .overlay(alignment: .top) {
            Divider()
        }
    }

    private var childBottomPlayerDeck: some View {
        let childRates: [Float] = [0.75, 0.85, 1.0]
        return VStack(spacing: 10) {
            PlaybackProgressBarView(
                progress: player.progress,
                sleepRemainingSeconds: player.sleepRemainingSeconds,
                onSeek: { targetMs in
                    followPlayback = true
                    player.seek(toMs: targetMs)
                }
            )

            HStack(spacing: 12) {
                Button {
                    followPlayback = true
                    player.playPreviousSentence()
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "backward.fill")
                            .font(.title3)
                        Text("上一句")
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.plain)

                Button {
                    followPlayback = true
                    player.replayCurrentSentence()
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.title3)
                        Text("重读本句")
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(BrandPalette.oceanTeal)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.plain)

                Button {
                    player.togglePlayPause()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 58, height: 58)
                        .background(BrandPalette.clownfishOrange, in: Circle())
                        .shadow(color: BrandPalette.clownfishOrange.opacity(0.28), radius: 8, y: 3)
                }
                .buttonStyle(.plain)

                Button {
                    followPlayback = true
                    player.playNextSentence()
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "forward.fill")
                            .font(.title3)
                        Text("下一句")
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.plain)

                Button {
                    let curIdx = childRates.firstIndex(where: { abs($0 - player.playbackRate) < 0.03 }) ?? 1
                    player.playbackRate = childRates[(curIdx + 1) % childRates.count]
                } label: {
                    VStack(spacing: 3) {
                        Text(String(format: "%.2gx", player.playbackRate))
                            .font(.subheadline.weight(.bold).monospacedDigit())
                        Text("语速")
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(BrandPalette.clownfishOrange)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .background(.regularMaterial)
        .overlay(alignment: .top) {
            Divider()
        }
    }
}

private struct BookIllustrationSheet: View {
    let image: UIImage
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        AppNavigationView {
            GeometryReader { geometry in
                let width = max(1, geometry.size.width - 24)
                let zoom = min(4, max(1, scale * magnification))
                ScrollView([.horizontal, .vertical]) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: width * zoom)
                        .padding(12)
                        .accessibilityLabel(title)
                        .onTapGesture(count: 2) { scale = (scale > 1 ? 1 : 2) }
                        .simultaneousGesture(
                            MagnificationGesture()
                                .updating($magnification) { value, state, _ in state = value }
                                .onEnded { value in scale = min(4, max(1, scale * value)) }
                        )
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}


private struct ChildActivePinyinParagraphWrapper: View {
    let bookId: String
    let bookTitle: String
    let chapterId: String
    let paragraph: ParagraphItem
    let activeSentence: SentenceItem?
    @ObservedObject var progress: PlaybackProgressModel
    let fontSize: Double
    let lineSpacing: Double
    let showPinyin: Bool
    let isChildMode: Bool
    let theme: ReaderTheme
    let onTapSentence: (SentenceItem) -> Void
    let onTapCharacter: (CharacterTapPayload) -> Void

    private var spokenCharIndex: Int? {
        guard let sentence = activeSentence else { return nil }
        let total = sentence.displayText.count
        guard total > 0 else { return nil }
        let span = max(1, sentence.endMs - sentence.startMs)
        let elapsed = progress.currentMs - sentence.startMs
        let ratio = min(1.0, max(0.0, Double(elapsed) / Double(span)))
        return min(total - 1, max(0, Int(floor(Double(total) * ratio))))
    }

    var body: some View {
        PinyinParagraphView(
            bookId: bookId,
            bookTitle: bookTitle,
            chapterId: chapterId,
            paragraph: paragraph,
            activeSentenceId: activeSentence?.id,
            activeSpokenCharIndex: spokenCharIndex,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            showPinyin: showPinyin,
            isChildMode: isChildMode,
            theme: theme,
            onTapSentence: onTapSentence,
            onTapCharacter: onTapCharacter
        )
    }
}

private struct PlayerInlineSubtitleBar: View {
    let sentence: SentenceItem
    @ObservedObject var progress: PlaybackProgressModel

    private var ratio: Double {
        let span = max(1, sentence.endMs - sentence.startMs)
        let elapsed = progress.currentMs - sentence.startMs
        return min(1.0, max(0.0, Double(elapsed) / Double(span)))
    }

    private var sweptText: AttributedString {
        let text = sentence.displayText
        var attributed = AttributedString(text)
        let totalChars = text.count
        guard totalChars > 0 else { return attributed }

        let spokenCount = min(totalChars, max(1, Int(ceil(Double(totalChars) * ratio))))
        let splitIdx = text.index(text.startIndex, offsetBy: spokenCount)
        if let attrSplit = AttributedString.Index(splitIdx, within: attributed) {
            attributed[attributed.startIndex..<attrSplit].foregroundColor = .primary
            if attrSplit < attributed.endIndex {
                attributed[attrSplit..<attributed.endIndex].foregroundColor = .secondary
            }
        }
        return attributed
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform")
                .font(.caption.weight(.semibold))
                .foregroundStyle(BrandPalette.clownfishOrange)

            Text(sweptText)
                .font(.footnote.weight(.medium))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct PlaybackProgressBarView: View {
    @ObservedObject var progress: PlaybackProgressModel
    let sleepRemainingSeconds: Int?
    let onSeek: (Int) -> Void

    @State private var isDragging = false
    @State private var dragMs: Double = 0

    var body: some View {
        let maxVal = Double(max(1, progress.durationMs))
        let sliderBinding = Binding<Double>(
            get: {
                let raw = isDragging ? dragMs : Double(progress.currentMs)
                return min(max(0, raw), maxVal)
            },
            set: { newVal in
                dragMs = newVal
            }
        )
        let displayedSec = isDragging ? (Int(dragMs) / 1000) : progress.currentSecond

        VStack(spacing: 2) {
            Slider(
                value: sliderBinding,
                in: 0...maxVal,
                onEditingChanged: { editing in
                    if editing {
                        dragMs = Double(progress.currentMs)
                        isDragging = true
                    } else {
                        isDragging = false
                        onSeek(Int(dragMs))
                    }
                }
            )
            .tint(BrandPalette.clownfishOrange)

            HStack {
                Text(TimeFormatter.string(fromSeconds: displayedSec))
                    .transaction { $0.animation = nil }
                Spacer()
                if let sleepRemainingSeconds {
                    SleepTimerCountdown(seconds: sleepRemainingSeconds)
                    Spacer()
                }
                Text(TimeFormatter.string(fromMs: progress.durationMs))
                    .transaction { $0.animation = nil }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }
}

private struct SleepTimerCountdown: View {
    let seconds: Int

    var body: some View {
        let time = TimeFormatter.string(fromSeconds: seconds)
        Label(time, systemImage: "moon")
            .font(.caption.monospacedDigit())
            .foregroundStyle(BrandPalette.clownfishOrange)
            .accessibilityLabel("睡眠定时剩余")
            .accessibilityValue(time)
    }
}

private struct ParagraphBlockView: View, Equatable {
    let chapterId: String
    let paragraph: ParagraphItem
    let activeSentenceId: String?
    let paragraphHighlights: [BookHighlight]
    let activeSelectionRange: NSRange?
    let fontSize: Double
    let lineSpacing: Double
    let theme: ReaderTheme
    let onTapSentence: (SentenceItem) -> Void
    let onTapHighlight: (BookHighlight) -> Void
    let onSelectRange: (NSRange, String, SentenceItem?) -> Void
    let onDismissSelection: () -> Void

    static nonisolated func == (lhs: ParagraphBlockView, rhs: ParagraphBlockView) -> Bool {
        let lhsContains = lhs.activeSentenceId.map { id in lhs.paragraph.sentences.contains(where: { $0.id == id }) } ?? false
        let rhsContains = rhs.activeSentenceId.map { id in rhs.paragraph.sentences.contains(where: { $0.id == id }) } ?? false
        return lhs.chapterId == rhs.chapterId
            && lhs.paragraph == rhs.paragraph
            && lhsContains == rhsContains
            && (!lhsContains || lhs.activeSentenceId == rhs.activeSentenceId)
            && lhs.paragraphHighlights == rhs.paragraphHighlights
            && lhs.activeSelectionRange == rhs.activeSelectionRange
            && lhs.fontSize == rhs.fontSize
            && lhs.lineSpacing == rhs.lineSpacing
            && lhs.theme == rhs.theme
    }

    var body: some View {
        Group {
            if paragraph.kind == .quote {
                HStack(alignment: .top, spacing: 12) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(BrandPalette.clownfishOrange.opacity(0.7))
                        .frame(width: 3)
                    paragraphTextView
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 12)
                .background(theme.surfaceColor.opacity(0.75), in: RoundedRectangle(cornerRadius: 10))
                .padding(.bottom, 16)
            } else {
                paragraphTextView
                    .padding(.top, paragraph.kind == .subheading ? 16 : 0)
                    .padding(.bottom, paragraph.kind == .heading ? 22 : 15)
            }
        }
    }

    private var paragraphTextView: some View {
        HighlightedParagraphView(
            chapterId: chapterId,
            paragraph: paragraph,
            activeSentenceId: activeSentenceId,
            paragraphHighlights: paragraphHighlights,
            activeSelectionRange: activeSelectionRange,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            theme: theme,
            onTapSentence: onTapSentence,
            onTapHighlight: onTapHighlight,
            onSelectRange: onSelectRange,
            onDismissSelection: onDismissSelection
        )
    }
}

private struct HighlightedParagraphView: UIViewRepresentable {
    let chapterId: String
    let paragraph: ParagraphItem
    let activeSentenceId: String?
    let paragraphHighlights: [BookHighlight]
    let activeSelectionRange: NSRange?
    let fontSize: Double
    let lineSpacing: Double
    let theme: ReaderTheme
    let onTapSentence: (SentenceItem) -> Void
    let onTapHighlight: (BookHighlight) -> Void
    let onSelectRange: (NSRange, String, SentenceItem?) -> Void
    let onDismissSelection: () -> Void

    func makeUIView(context: Context) -> ParagraphTextUIView {
        let view = ParagraphTextUIView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.contentMode = .redraw
        return view
    }

    func updateUIView(_ uiView: ParagraphTextUIView, context: Context) {
        uiView.configure(
            chapterId: chapterId,
            paragraph: paragraph,
            activeSentenceId: activeSentenceId,
            paragraphHighlights: paragraphHighlights,
            activeSelectionRange: activeSelectionRange,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            theme: theme,
            onTapSentence: onTapSentence,
            onTapHighlight: onTapHighlight,
            onSelectRange: onSelectRange,
            onDismissSelection: onDismissSelection
        )
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ParagraphTextUIView, context: Context) -> CGSize? {
        let targetWidth = proposal.width ?? UIScreen.main.bounds.width - 36
        return uiView.measureSize(forWidth: targetWidth)
    }
}

private final class ParagraphTextUIView: UIView, UIGestureRecognizerDelegate {
    private enum DraggingHandle {
        case start
        case end
    }

    private let textStorage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let textContainer = NSTextContainer(size: .zero)

    private var sentenceRanges: [(sentence: SentenceItem, range: NSRange)] = []
    private var activeRange: NSRange?
    private var savedHighlights: [BookHighlight] = []
    private var selectionRange: NSRange?

    private var startHandleHitRect: CGRect = .null
    private var endHandleHitRect: CGRect = .null
    private var draggingHandle: DraggingHandle?

    private var highlightColor: UIColor = .clear
    private var activeFont: UIFont = UIFont.systemFont(ofSize: 19)
    private var onTapSentence: ((SentenceItem) -> Void)?
    private var onTapHighlight: ((BookHighlight) -> Void)?
    private var onSelectRange: ((NSRange, String, SentenceItem?) -> Void)?
    private var onDismissSelection: (() -> Void)?

    private var currentChapterId: String?
    private var currentParagraphId: String?
    private var currentDisplayText: String?
    private var currentSentenceCount: Int = -1
    private var currentActiveSentenceId: String?
    private var currentFontSize: Double = 0
    private var currentLineSpacing: Double = 0
    private var currentTheme: ReaderTheme = .paper
    private var lastLayoutWidth: CGFloat = 0

    private let horizontalInset: CGFloat = 4.0
    private let verticalInset: CGFloat = 4.0

    private var panGesture: UIPanGestureRecognizer!

    override init(frame: CGRect) {
        super.init(frame: frame)
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        addGestureRecognizer(tap)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        longPress.delegate = self
        addGestureRecognizer(longPress)

        panGesture = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        panGesture.delegate = self
        addGestureRecognizer(panGesture)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        chapterId: String,
        paragraph: ParagraphItem,
        activeSentenceId: String?,
        paragraphHighlights: [BookHighlight],
        activeSelectionRange: NSRange?,
        fontSize: Double,
        lineSpacing: Double,
        theme: ReaderTheme,
        onTapSentence: @escaping (SentenceItem) -> Void,
        onTapHighlight: @escaping (BookHighlight) -> Void,
        onSelectRange: @escaping (NSRange, String, SentenceItem?) -> Void,
        onDismissSelection: @escaping () -> Void
    ) {
        self.onTapSentence = onTapSentence
        self.onTapHighlight = onTapHighlight
        self.onSelectRange = onSelectRange
        self.onDismissSelection = onDismissSelection
        self.highlightColor = UIColor(theme.highlightBackground)

        let needsTextRebuild =
            currentChapterId != chapterId
            || currentParagraphId != paragraph.id
            || currentDisplayText != paragraph.displayText
            || currentSentenceCount != paragraph.sentences.count
            || currentFontSize != fontSize
            || currentLineSpacing != lineSpacing
            || currentTheme != theme

        if needsTextRebuild {
            currentChapterId = chapterId
            currentParagraphId = paragraph.id
            currentDisplayText = paragraph.displayText
            currentSentenceCount = paragraph.sentences.count
            currentFontSize = fontSize
            currentLineSpacing = lineSpacing
            currentTheme = theme

            let font = resolvedFont(kind: paragraph.kind, size: fontSize)
            activeFont = font

            let pStyle = NSMutableParagraphStyle()
            pStyle.lineSpacing = CGFloat(lineSpacing)
            pStyle.lineBreakMode = .byWordWrapping

            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor(theme.textColor),
                .paragraphStyle: pStyle
            ]

            let full = NSMutableAttributedString()
            var ranges: [(SentenceItem, NSRange)] = []
            for (idx, sentence) in paragraph.sentences.enumerated() {
                let start = full.length
                let seg = NSAttributedString(string: sentence.displayText, attributes: attrs)
                full.append(seg)
                let len = full.length - start
                ranges.append((sentence, NSRange(location: start, length: len)))
                if idx + 1 < paragraph.sentences.count {
                    full.append(NSAttributedString(string: " ", attributes: attrs))
                }
            }
            sentenceRanges = ranges
            textStorage.setAttributedString(full)
            invalidateIntrinsicContentSize()
        }

        let highlightsChanged = savedHighlights != paragraphHighlights
        let selectionChanged = selectionRange != activeSelectionRange
        let activeChanged = currentActiveSentenceId != activeSentenceId

        if needsTextRebuild || highlightsChanged || selectionChanged || activeChanged {
            savedHighlights = paragraphHighlights
            selectionRange = activeSelectionRange
            currentActiveSentenceId = activeSentenceId
            if let activeSentenceId,
               let match = sentenceRanges.first(where: { $0.sentence.id == activeSentenceId }) {
                activeRange = match.range
            } else {
                activeRange = nil
            }
            setNeedsDisplay()
        }
    }

    private func resolvedFont(kind: ParagraphKind, size: Double) -> UIFont {
        switch kind {
        case .heading:
            return UIFont(name: "PingFangSC-Semibold", size: CGFloat(size + 6))
                ?? UIFont.systemFont(ofSize: CGFloat(size + 6), weight: .bold)
        case .subheading:
            return UIFont(name: "PingFangSC-Semibold", size: CGFloat(size + 2))
                ?? UIFont.systemFont(ofSize: CGFloat(size + 2), weight: .semibold)
        case .quote:
            return UIFont(name: "PingFangSC-Regular", size: CGFloat(size - 1))
                ?? UIFont.systemFont(ofSize: CGFloat(size - 1), weight: .regular)
        case .body:
            return UIFont(name: "PingFangSC-Regular", size: CGFloat(size))
                ?? UIFont.systemFont(ofSize: CGFloat(size), weight: .regular)
        }
    }

    func measureSize(forWidth width: CGFloat) -> CGSize {
        let usableWidth = max(40, width - horizontalInset * 2)
        textContainer.size = CGSize(width: usableWidth, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        return CGSize(width: width, height: ceil(used.height) + verticalInset * 2)
    }

    override var intrinsicContentSize: CGSize {
        let width = bounds.width > 0 ? bounds.width : UIScreen.main.bounds.width - 36
        return CGSize(width: UIView.noIntrinsicMetric, height: measureSize(forWidth: width).height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if abs(bounds.width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = bounds.width
            if #unavailable(iOS 16.0) { invalidateIntrinsicContentSize() }
            setNeedsDisplay()
        }
    }

    override func draw(_ rect: CGRect) {
        let usableWidth = max(40, bounds.width - horizontalInset * 2)
        textContainer.size = CGSize(width: usableWidth, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)

        let drawOrigin = CGPoint(x: horizontalInset, y: verticalInset)
        let totalLen = textStorage.length

        // 1. 绘制用户已保存划线（柔和底纹 + 底部圆头彩色下划线）
        for item in savedHighlights {
            let safeStart = min(max(0, item.charStart), totalLen)
            let safeEnd = min(max(safeStart, item.charEnd), totalLen)
            let nsRange = NSRange(location: safeStart, length: safeEnd - safeStart)
            guard nsRange.length > 0 else { continue }

            let fillColor = item.color.uiFillColor(for: currentTheme)
            let lineColor = item.color.uiUnderlineColor(for: currentTheme)

            for seg in lineSegments(for: nsRange, origin: drawOrigin) {
                let bgRect = CGRect(
                    x: seg.box.minX - 1.5,
                    y: seg.box.minY,
                    width: seg.box.width + 3,
                    height: seg.box.height
                )
                fillColor.setFill()
                UIBezierPath(roundedRect: bgRect, cornerRadius: 4).fill()

                let underlineRect = CGRect(
                    x: seg.box.minX,
                    y: seg.bottomY + 1.0,
                    width: max(4, seg.box.width),
                    height: 2.2
                )
                lineColor.setFill()
                UIBezierPath(roundedRect: underlineRect, cornerRadius: 1.1).fill()
            }
        }

        // 2. 绘制正在朗读句子的暖色高亮底块
        if let activeRange, activeRange.length > 0 {
            for seg in lineSegments(for: activeRange, origin: drawOrigin) {
                let highlightRect = CGRect(
                    x: seg.box.minX - 3.5,
                    y: seg.box.minY,
                    width: seg.box.width + 7.0,
                    height: seg.box.height
                )
                let path = UIBezierPath(roundedRect: highlightRect, cornerRadius: 5.5)
                highlightColor.setFill()
                path.fill()
            }
        }

        // 3. 绘制正在微调中的选区底色
        startHandleHitRect = .null
        endHandleHitRect = .null
        var firstSegRect: CGRect?
        var lastSegRect: CGRect?

        if let selectionRange, selectionRange.length > 0 {
            let safeStart = min(max(0, selectionRange.location), totalLen)
            let safeEnd = min(max(safeStart, selectionRange.location + selectionRange.length), totalLen)
            let safeRange = NSRange(location: safeStart, length: safeEnd - safeStart)
            if safeRange.length > 0 {
                let selColor = UIColor(BrandPalette.clownfishOrange).withAlphaComponent(currentTheme == .night ? 0.34 : 0.22)
                for seg in lineSegments(for: safeRange, origin: drawOrigin) {
                    if firstSegRect == nil { firstSegRect = seg.box }
                    lastSegRect = seg.box
                    let bg = CGRect(x: seg.box.minX - 2, y: seg.box.minY, width: seg.box.width + 4, height: seg.box.height)
                    selColor.setFill()
                    UIBezierPath(roundedRect: bg, cornerRadius: 4).fill()
                }
            }
        }

        // 4. 绘制文字字形
        let allGlyphs = layoutManager.glyphRange(for: textContainer)
        layoutManager.drawGlyphs(forGlyphRange: allGlyphs, at: drawOrigin)

        // 5. 绘制左右两端水滴手柄（置于字形之上，并保存 44×44pt 触摸热区）
        if let firstRect = firstSegRect, let lastRect = lastSegRect {
            let handleColor = UIColor(BrandPalette.clownfishOrange)
            handleColor.setFill()
            handleColor.setStroke()

            // 左手手柄（顶部圆点 + 竖线）
            let startX = firstRect.minX
            let startStem = UIBezierPath(rect: CGRect(x: startX - 1, y: firstRect.minY - 3, width: 2, height: firstRect.height + 3))
            startStem.fill()
            let startKnobCenter = CGPoint(x: startX, y: firstRect.minY - 6)
            UIBezierPath(arcCenter: startKnobCenter, radius: 5.5, startAngle: 0, endAngle: .pi * 2, clockwise: true).fill()
            startHandleHitRect = CGRect(x: startX - 22, y: firstRect.minY - 26, width: 44, height: firstRect.height + 34)

            // 右手手柄（竖线 + 底部圆点）
            let endX = lastRect.maxX
            let endStem = UIBezierPath(rect: CGRect(x: endX - 1, y: lastRect.minY, width: 2, height: lastRect.height + 3))
            endStem.fill()
            let endKnobCenter = CGPoint(x: endX, y: lastRect.maxY + 6)
            UIBezierPath(arcCenter: endKnobCenter, radius: 5.5, startAngle: 0, endAngle: .pi * 2, clockwise: true).fill()
            endHandleHitRect = CGRect(x: endX - 22, y: lastRect.minY - 8, width: 44, height: lastRect.height + 34)
        }
    }

    private func lineSegments(
        for charRange: NSRange,
        origin: CGPoint
    ) -> [(box: CGRect, bottomY: CGFloat)] {
        let lm = layoutManager
        let tc = textContainer
        let font = activeFont
        let vInset = verticalInset
        let glyphRange = lm.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
        var results: [(box: CGRect, bottomY: CGFloat)] = []
        lm.enumerateLineFragments(forGlyphRange: glyphRange) { lineRect, _, _, lineGlyphRange, _ in
            let intersect = NSIntersectionRange(glyphRange, lineGlyphRange)
            guard intersect.length > 0 else { return }

            let segRect = lm.boundingRect(forGlyphRange: intersect, in: tc)
            let glyphLoc = lm.location(forGlyphAt: intersect.location)
            let baselineY = lineRect.minY + glyphLoc.y + vInset
            let topY = baselineY - font.ascender + 0.5
            let bottomY = baselineY - font.descender - 0.5
            let box = CGRect(
                x: origin.x + segRect.minX,
                y: topY,
                width: max(2.0, segRect.width),
                height: max(4.0, bottomY - topY)
            )
            results.append((box: box, bottomY: bottomY))
        }
        return results
    }

    private func charIndex(at point: CGPoint) -> Int? {
        let usableWidth = max(40, bounds.width - horizontalInset * 2)
        textContainer.size = CGSize(width: usableWidth, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)
        guard layoutManager.numberOfGlyphs > 0 else { return nil }

        let textPoint = CGPoint(x: point.x - horizontalInset, y: point.y - verticalInset)
        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(
            for: textPoint,
            in: textContainer,
            fractionOfDistanceThroughGlyph: &fraction
        )
        guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }
        let rawChar = layoutManager.characterIndexForGlyph(at: glyphIndex)
        let nsStr = textStorage.string as NSString
        guard nsStr.length > 0 else { return nil }
        let safeIdx = min(max(0, rawChar), nsStr.length - 1)
        let composed = nsStr.rangeOfComposedCharacterSequence(at: safeIdx)
        return fraction > 0.5 ? composed.location + composed.length : composed.location
    }

    private func sentence(at point: CGPoint) -> (sentence: SentenceItem, range: NSRange)? {
        let usableWidth = max(40, bounds.width - horizontalInset * 2)
        textContainer.size = CGSize(width: usableWidth, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)

        let textPoint = CGPoint(x: point.x - horizontalInset, y: point.y - verticalInset)
        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(
            for: textPoint,
            in: textContainer,
            fractionOfDistanceThroughGlyph: &fraction
        )
        guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }

        let lineRect = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        guard textPoint.x >= lineRect.minX - 6 && textPoint.x <= lineRect.maxX + 6 &&
              textPoint.y >= lineRect.minY - 6 && textPoint.y <= lineRect.maxY + 6 else {
            return nil
        }

        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        return sentenceRanges.first(where: { NSLocationInRange(charIndex, $0.range) })
    }

    private func highlight(at point: CGPoint) -> BookHighlight? {
        guard !savedHighlights.isEmpty else { return nil }
        let usableWidth = max(40, bounds.width - horizontalInset * 2)
        textContainer.size = CGSize(width: usableWidth, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)

        let textPoint = CGPoint(x: point.x - horizontalInset, y: point.y - verticalInset)
        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(for: textPoint, in: textContainer, fractionOfDistanceThroughGlyph: &fraction)
        guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }
        let lineRect = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        guard textPoint.x >= lineRect.minX - 6 && textPoint.x <= lineRect.maxX + 6 &&
              textPoint.y >= lineRect.minY - 6 && textPoint.y <= lineRect.maxY + 6 else {
            return nil
        }
        let charIdx = layoutManager.characterIndexForGlyph(at: glyphIndex)
        return savedHighlights.first { charIdx >= $0.charStart && charIdx < $0.charEnd }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGesture {
            guard selectionRange != nil else { return false }
            let pt = gestureRecognizer.location(in: self)
            return (!startHandleHitRect.isNull && startHandleHitRect.contains(pt))
                || (!endHandleHitRect.isNull && endHandleHitRect.contains(pt))
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        let pt = touch.location(in: self)
        if gestureRecognizer === panGesture {
            guard selectionRange != nil else { return false }
            return (!startHandleHitRect.isNull && startHandleHitRect.contains(pt))
                || (!endHandleHitRect.isNull && endHandleHitRect.contains(pt))
        }
        if selectionRange != nil {
            return true
        }
        return sentence(at: pt) != nil || highlight(at: pt) != nil
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        if selectionRange != nil {
            onDismissSelection?()
            return
        }
        let pt = recognizer.location(in: self)
        if let hitHighlight = highlight(at: pt) {
            onTapHighlight?(hitHighlight)
            return
        }
        if let hit = sentence(at: pt) {
            onTapSentence?(hit.sentence)
        }
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began else { return }
        let pt = recognizer.location(in: self)
        if let hit = sentence(at: pt) {
            let feedback = UIImpactFeedbackGenerator(style: .medium)
            feedback.impactOccurred()
            let nsStr = textStorage.string as NSString
            let text = nsStr.substring(with: hit.range)
            onSelectRange?(hit.range, text, hit.sentence)
        }
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let currentRange = selectionRange else { return }
        let nsStr = textStorage.string as NSString
        guard nsStr.length > 0 else { return }

        let pt = recognizer.location(in: self)
        switch recognizer.state {
        case .began:
            let distStart = startHandleHitRect.isNull ? .greatestFiniteMagnitude : hypot(pt.x - startHandleHitRect.midX, pt.y - startHandleHitRect.midY)
            let distEnd = endHandleHitRect.isNull ? .greatestFiniteMagnitude : hypot(pt.x - endHandleHitRect.midX, pt.y - endHandleHitRect.midY)
            draggingHandle = distStart <= distEnd ? .start : .end

        case .changed, .ended:
            guard let handle = draggingHandle, let rawTarget = charIndex(at: pt) else { return }
            var start = currentRange.location
            var end = currentRange.location + currentRange.length

            switch handle {
            case .start:
                if rawTarget < end {
                    start = rawTarget
                } else if rawTarget > end {
                    start = end
                    end = rawTarget
                    draggingHandle = .end
                }
            case .end:
                if rawTarget > start {
                    end = rawTarget
                } else if rawTarget < start {
                    end = start
                    start = rawTarget
                    draggingHandle = .start
                }
            }

            start = min(max(0, start), nsStr.length - 1)
            end = min(max(start + 1, end), nsStr.length)

            let startSeq = nsStr.rangeOfComposedCharacterSequence(at: start)
            start = startSeq.location
            if end < nsStr.length {
                let endSeq = nsStr.rangeOfComposedCharacterSequence(at: end)
                if end > endSeq.location && end < endSeq.location + endSeq.length {
                    end = endSeq.location + endSeq.length
                }
            }
            if end <= start {
                end = min(nsStr.length, startSeq.location + startSeq.length)
            }

            let updatedRange = NSRange(location: start, length: max(1, end - start))
            let updatedText = nsStr.substring(with: updatedRange)
            let matchedSentence = sentenceRanges.first { NSIntersectionRange($0.range, updatedRange).length > 0 }?.sentence
            selectionRange = updatedRange
            setNeedsDisplay()
            onSelectRange?(updatedRange, updatedText, matchedSentence)

            if recognizer.state == .ended {
                draggingHandle = nil
            }
        case .cancelled, .failed:
            draggingHandle = nil
        default:
            break
        }
    }
}
