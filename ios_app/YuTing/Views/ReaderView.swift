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
    let stats: ReadingStatsStore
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
    @State private var readingPageNavigator = ReaderPageNavigator()
    @State private var lyricsPageNavigator = ReaderPageNavigator()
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
        let title = currentChapterId == nil || canPlay ? label : String(localized: "\(label)（本章无音频）")
        return Button {
            guard player.selectedVoice(for: book) != id else { return }
            player.selectVoice(id, for: book)
            scrollToActiveTrigger &+= 1
            if currentChapterId != nil && !canPlay {
                showToast(String(localized: "本章暂无「\(label)」音频"))
            } else {
                showToast(String(localized: "已切换到「\(label)」"))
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
                    showToast(settings.showPinyin ? String(localized: "已开启拼音") : String(localized: "已关闭拼音"))
                } label: {
                    Label(settings.showPinyin ? String(localized: "关闭拼音") : String(localized: "显示拼音"), systemImage: "textformat")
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
        ReadingSettingsStore.supportsChineseLearningFeatures && (settings.showPinyin || settings.isChildModeEnabled)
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

    private var playbackPosition: BookReadingPosition? {
        guard player.currentBook?.bookId == book.bookId, let chapter = player.currentChapter else { return nil }
        return playbackParagraph ?? BookReadingPosition(chapterId: chapter.id)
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
                    pageNavigator: lyricsPageNavigator,
                    playbackScrollRequest: scrollToActiveTrigger,
                    theme: effectiveTheme,
                    showPinyin: ReadingSettingsStore.supportsChineseLearningFeatures && settings.showPinyin,
                    isChildMode: ReadingSettingsStore.supportsChineseLearningFeatures && settings.isChildModeEnabled,
                    onQuickHighlight: { chapter, sentence, color in
                        if saveSentenceHighlight(sentence, chapter: chapter, color: color) != nil {
                            showToast(String(localized: "已用\(color.displayName)划线"))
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
                .transition(.opacity)
            } else {
                readingModeBody
                    .transition(.opacity)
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
            .animation(.spring(response: 0.28, dampingFraction: 0.84), value: toastMessage)
        }
        .animation(.easeInOut(duration: 0.22), value: displayMode)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let chapter = player.currentChapter,
               player.currentBook?.bookId == book.bookId,
               library.isChapterDownloaded(bookId: book.bookId, chapter: chapter) {
                if settings.isChildModeEnabled {
                    ReaderChildBottomBar(player: player, onFollowPlayback: { followPlayback = true })
                } else {
                    ReaderAdultBottomBar(
                        player: player,
                        showSubtitleBar: displayMode == .reading,
                        activeSentence: activeSentenceObject,
                        shouldShowReturnButton: shouldShowReturnButton,
                        onSwitchToLyrics: {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                displayMode = .lyrics
                            }
                        },
                        onReturnToActive: {
                            followPlayback = true
                            scrollToActiveTrigger &+= 1
                        },
                        onFollowPlayback: { followPlayback = true }
                    )
                }
            } else {
                SleepTimerBottomStripView(sleepTimer: player.sleepTimerModel)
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
                jumpToTarget(
                    chapterId: jump.chapterId,
                    startMs: jump.startMs,
                    sentenceId: jump.sentenceId,
                    paragraphId: nil,
                    autoPlay: false
                )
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
        .onValueChange(of: usePinyinLayout) { enabled in
            if enabled {
                activeSelection = nil
            }
        }
        .onValueChange(of: player.alignment?.chapterId) { _ in
            if let align = player.alignment, usePinyinLayout {
                PinyinService.shared.preheat(alignment: align)
            }
        }
        .onValueChange(of: settings.showPinyin) { enabled in
            if ReadingSettingsStore.supportsChineseLearningFeatures, enabled, let align = player.alignment {
                PinyinService.shared.preheat(alignment: align)
            }
        }
        .onDisappear {
            saveReadingPosition()
            player.flushProgressToUI()
            stats.flush()
            highlights.flush()
            vocabulary.flush()
            CharacterSpeechService.shared.stop()
        }
        .onValueChange(of: scenePhase) { phase in
            if phase != .active {
                saveReadingPosition()
                stats.flush()
            }
        }
        .sheet(isPresented: $showSearchSheet) {
            BookSearchView(
                scope: .singleBook(book: currentBookManifest, currentChapterId: visibleChapterId),
                library: library,
                onSelectBook: { _ in },
                onSelectHit: { _, hit in
                    jumpToTarget(
                        chapterId: hit.chapterId,
                        startMs: hit.audioStartMs,
                        sentenceId: hit.sentenceId,
                        paragraphId: hit.paragraphId,
                        autoPlay: false
                    )
                    showToast(String(localized: "已定位到「\(hit.chapterTitle)」"))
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
                    jumpToTarget(
                        chapterId: item.chapterId,
                        startMs: item.audioStartMs,
                        sentenceId: item.sentenceId,
                        paragraphId: item.paragraphId,
                        autoPlay: true
                    )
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
                    let matchedSentenceAndParagraph = resolvePosition(forSavedChar: savedChar)
                    jumpToTarget(
                        chapterId: savedChar.chapterId,
                        startMs: savedChar.audioStartMs,
                        sentenceId: matchedSentenceAndParagraph.sentenceId,
                        paragraphId: matchedSentenceAndParagraph.paragraphId,
                        autoPlay: true
                    )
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

    private func jumpToTarget(
        chapterId: String,
        startMs: Int,
        sentenceId: String?,
        paragraphId: String?,
        autoPlay: Bool
    ) {
        followPlayback = true
        player.openBook(
            currentBookManifest,
            chapterId: chapterId,
            startMs: startMs,
            sentenceId: sentenceId,
            autoPlay: autoPlay
        )
        if displayMode == .reading,
           let chapter = player.currentChapter,
           !library.isChapterDownloaded(bookId: book.bookId, chapter: chapter) {
            if let paragraphId {
                requestedReadingPosition = BookReadingPosition(chapterId: chapter.id, itemId: paragraphId)
            } else if let sentenceId,
                      let paragraph = player.alignment?.paragraphs.first(where: { $0.sentences.contains(where: { $0.id == sentenceId }) }) {
                requestedReadingPosition = BookReadingPosition(chapterId: chapter.id, itemId: paragraph.id)
            }
        }
        scrollToActiveTrigger &+= 1
    }

    private func resolvePosition(forSavedChar savedChar: SavedCharacter) -> (sentenceId: String?, paragraphId: String?) {
        guard let chapter = readingChapters.first(where: { $0.id == savedChar.chapterId }) else {
            return (nil, nil)
        }
        let alignment: ChapterAlignment?
        if case let .available(cached, _) = chapterCache.content(for: chapter) {
            alignment = cached
        } else {
            alignment = library.loadAlignment(bookId: book.bookId, chapter: chapter)
        }
        guard let alignment else { return (nil, nil) }

        if let p = alignment.paragraphs.first(where: { para in
            para.sentences.contains(where: { $0.displayText == savedChar.contextSentence })
        }) {
            let sid = p.sentences.first(where: { $0.displayText == savedChar.contextSentence })?.id
            return (sid, p.id)
        }
        return (nil, nil)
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
                        ReaderScrollViewBridge(navigator: readingPageNavigator, canTurn: activeSelection == nil) {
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
                    PlaybackFollowBanner {
                        followPlayback = true
                        scrollReader(proxy, to: target, anchor: .center, animated: true)
                    }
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
            .animation(.spring(response: 0.3, dampingFraction: 0.82), value: shouldShowReturnButton)
            .animation(.spring(response: 0.28, dampingFraction: 0.84), value: activeSelection != nil)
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
            let chapterHighlights = highlights.highlights(bookId: book.bookId, chapterId: chapter.id)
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
                .task(id: chapter.alignmentFile) {
                    await chapterCache.loadAsync(chapter, bookId: book.bookId, library: library)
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
        let height = readingPageNavigator.scrollView?.bounds.height ?? .greatestFiniteMagnitude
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
        if let page = paragraph.pdfPage { return String(localized: "第 \(page) 页原图") }
        return paragraph.imageAlt.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "插图")
    }

    @ViewBuilder
    private func illustrationBlock(_ paragraph: ParagraphItem, file: String) -> some View {
        let exists = library.illustrationExists(bookId: currentBookManifest.bookId, file: file)
        if paragraph.pdfPage != nil {
            if exists {
                Button {
                    openedIllustration = paragraph
                } label: {
                    Label(illustrationTitle(paragraph), systemImage: "doc.richtext")
                        .font(.subheadline)
                        .foregroundStyle(effectiveTheme.textColor)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(effectiveTheme.secondaryTextColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(illustrationTitle(paragraph))
            } else {
                Label("\(illustrationTitle(paragraph))未下载", systemImage: "photo")
                    .foregroundStyle(effectiveTheme.secondaryTextColor)
            }
        } else if let image = library.illustration(bookId: currentBookManifest.bookId, file: file) {
            Button {
                openedIllustration = paragraph
            } label: {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 560)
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
        let resolvedAlignment: ChapterAlignment?
        if case let .available(cached, _) = chapterCache.content(for: chapter) {
            resolvedAlignment = cached
        } else {
            resolvedAlignment = library.loadAlignment(bookId: book.bookId, chapter: chapter)
        }
        guard let alignment = resolvedAlignment,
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
                            .overlay(Circle().stroke(.white, lineWidth: isChosen ? 2 : 0))
                            .overlay(Circle().stroke(color.swatchColor, lineWidth: isChosen ? 2 : 0).padding(-2))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "使用\(color.displayName)划线"))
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
                actionButton(title: String(localized: "分享卡片"), icon: "square.and.arrow.up", tint: BrandPalette.clownfishOrange) {
                    let saved = ensureHighlightSaved(selection, defaultColor: currentColor ?? .coral)
                    activeSelection = nil
                    if let saved {
                        shareHighlight = saved
                    }
                }

                actionButton(title: existing?.note?.isEmpty == false ? String(localized: "改想法") : String(localized: "写想法"), icon: "pencil.line") {
                    noteDraft = existing?.note ?? ""
                    showNoteEditor = true
                }

                actionButton(title: String(localized: "复制"), icon: "doc.on.doc") {
                    UIPasteboard.general.string = selection.quoteText
                    activeSelection = nil
                    showToast(String(localized: "已复制到剪贴板"))
                }

                if existing != nil {
                    actionButton(title: String(localized: "听此处"), icon: "play.circle") {
                        followPlayback = true
                        player.openBook(currentBookManifest, chapterId: selection.chapterId, startMs: selection.audioStartMs,
                                        sentenceId: selection.sentenceId, autoPlay: true)
                        activeSelection = nil
                        scrollToActiveTrigger &+= 1
                    }

                    actionButton(title: String(localized: "删除"), icon: "trash", tint: .red) {
                        if let id = existing?.id {
                            highlights.delete(id: id)
                        }
                        activeSelection = nil
                        showToast(String(localized: "已取消划线"))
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
            showToast(String(localized: "已更新划线颜色"))
        } else if ensureHighlightSaved(selection, defaultColor: color) != nil {
            activeSelection = nil
            showToast(String(localized: "已添加划线"))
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
        return highlights.addHighlight(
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
                            showToast(String(localized: "想法已保存"))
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
        guard ReadingSettingsStore.supportsChineseLearningFeatures else { return }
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
