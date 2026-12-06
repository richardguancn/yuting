import AppKit
import SwiftUI

struct LibraryWorkshopView: View {
    @ObservedObject var store: AppStore
    @StateObject private var audioPlayer = LibraryAudioPlayer()

    @State private var selectedBookId: String?
    @State private var selectedChapterIds: Set<String> = []
    @State private var showingImportSheet = false
    @State private var editingIntroBook: LocalBookSummary?
    @State private var showVoiceOverridePanel = false
    @State private var isConsoleExpanded = false

    @State private var voiceMode: SynthesisVoiceMode = .authorPreferred
    @State private var speakerOverride: String = ""
    @State private var isEnteringCustomSpeaker = false
    @State private var refAudioOverride: String = ""

    private var effectiveSpeaker: String? {
        speakerOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : speakerOverride
    }

    private var effectiveRef: String? {
        refAudioOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : refAudioOverride
    }

    private var showsAuthorVoiceOptions: Bool {
        showVoiceOverridePanel && voiceMode == .authorPreferred
    }

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                bookListPane
                    .frame(minWidth: 170, idealWidth: 216, maxWidth: 248)

                bookDetailPane
                    .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()

            TaskConsolePane(store: store, isExpanded: $isConsoleExpanded)
        }
        .navigationTitle("书库与合成")
        .toolbar {
            ToolbarItemGroup {
                Button {
                    showingImportSheet = true
                } label: {
                    Label("导入电子书", systemImage: "plus.circle")
                }
                .help("支持 EPUB 和 PDF")
                .disabled(store.isRunningTask)

                Button {
                    store.reloadBooks(forceRescan: true)
                } label: {
                    Label("刷新书库", systemImage: "arrow.clockwise")
                }
                .help("重新扫描书库目录")

                Button {
                    store.openAudiobooksInFinder()
                } label: {
                    Label("打开目录", systemImage: "folder")
                }
                .help("在 Finder 中打开有声书目录")
            }
        }
        .sheet(isPresented: $showingImportSheet) {
            ImportEpubSheet(store: store) { newBookId in
                selectedBookId = newBookId
            }
        }
        .sheet(item: $editingIntroBook) { book in
            IntroEditorSheet(store: store, book: book)
        }
        .alert(item: $audioPlayer.failedTrack) { track in
            Alert(
                title: Text("无法播放音频"),
                message: Text("无法读取「\(track.title)」的音频。请检查文件，然后刷新书库。"),
                dismissButton: .default(Text("好"))
            )
        }
        .onAppear {
            if selectedBookId == nil {
                selectedBookId = store.books.first?.id
            }
        }
        .onChange(of: store.books) { _, newBooks in
            if selectedBookId == nil || !newBooks.contains(where: { $0.id == selectedBookId }) {
                selectedBookId = newBooks.first?.id
            }
        }
        .onChange(of: selectedBook) { _, book in
            selectedChapterIds.formIntersection(book?.dto.chapters.map(\.id) ?? [])
            if let track = audioPlayer.playback?.track,
               !audioPlayer.isLivePlayback,
               book?.publicAuthorRecording?.audioURL != track.audioURL,
               book?.chapterAudioFiles.values.contains(track.audioURL) != true {
                audioPlayer.stop()
            }
        }
        .onChange(of: selectedBookId) { _, _ in
            selectedChapterIds.removeAll()
            voiceMode = .authorPreferred
            speakerOverride = ""
            isEnteringCustomSpeaker = false
            refAudioOverride = ""
            audioPlayer.stop()
        }
        .onChange(of: showsAuthorVoiceOptions) { _, isVisible in
            if !isVisible, let track = audioPlayer.playback?.track,
               selectedBook?.publicAuthorRecording?.audioURL == track.audioURL {
                audioPlayer.stop()
            }
        }
        .onDisappear {
            audioPlayer.stop()
        }
        .onChange(of: store.isRunningTask) { _, running in
            if running {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isConsoleExpanded = true
                }
            }
        }
    }

    private var selectedBook: LocalBookSummary? {
        store.books.first(where: { $0.id == selectedBookId })
    }

    // MARK: - 书目列表

    private var bookListPane: some View {
        ScrollView {
            LazyVStack(spacing: 6) {
                ForEach(store.books) { book in
                    bookRowCard(book)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
    }

    private func bookRowCard(_ book: LocalBookSummary) -> some View {
        let isSelected = book.id == selectedBookId
        let isDone = book.dto.readyChapters == book.dto.totalChapters && book.dto.totalChapters > 0

        return Button {
            selectedBookId = book.id
        } label: {
            HStack(spacing: 10) {
                MacBookCoverThumbnail(url: book.coverFileURL, width: 34, height: 47)

                VStack(alignment: .leading, spacing: 3) {
                    Text(book.dto.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    Text(book.dto.author)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    HStack(spacing: 5) {
                        Text("\(book.dto.readyChapters)/\(book.dto.totalChapters) 章")
                            .font(.caption2.weight(.medium).monospacedDigit())
                            .foregroundStyle(isDone ? Color.green : .secondary)
                            .fixedSize()

                        if book.dto.totalDurationMs > 0 {
                            Text("· \(Formatters.durationSummary(ms: book.dto.totalDurationMs))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        if !book.hasCompleteIntros {
                            Image(systemName: "exclamationmark.circle")
                                .font(.caption2)
                                .foregroundStyle(BrandPalette.clownfishOrange)
                                .accessibilityLabel("缺少导读")
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(isSelected ? BrandPalette.clownfishOrange.opacity(0.12) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(isSelected ? BrandPalette.clownfishOrange.opacity(0.32) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(book.dto.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - 右侧详情主工作区

    @ViewBuilder
    private var bookDetailPane: some View {
        if let book = selectedBook {
            VStack(alignment: .leading, spacing: 0) {
                bookHeaderView(book)
                Divider()
                synthesisActionBar(book)
                Divider()
                chaptersTableView(book)
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: "books.vertical")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("暂无有声书")
                    .font(.headline)
                Text("点击右上角「导入电子书」导入 EPUB 或 PDF。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("导入电子书") {
                    showingImportSheet = true
                }
                .buttonStyle(.borderedProminent)
                .tint(BrandPalette.clownfishOrange)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func bookHeaderView(_ book: LocalBookSummary) -> some View {
        let voiceKind = book.dto.voiceMode == "voice_clone" ? String(localized: "声音克隆") : String(localized: "内置音色")
        let voiceDetails = [voiceKind, book.shortModelName, book.speaker]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                MacBookCoverThumbnail(url: book.coverFileURL, width: 48, height: 66)
                    .shadow(color: .black.opacity(0.12), radius: 3, y: 2)

                VStack(alignment: .leading, spacing: 4) {
                    Text(book.dto.title)
                        .font(.title2.weight(.semibold))
                        .lineLimit(2)
                        .help(book.dto.title)

                    Text(book.dto.author)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    HStack(spacing: 10) {
                        Label("\(book.dto.readyChapters)/\(book.dto.totalChapters) 章已合成", systemImage: "checkmark.circle")
                        Label(Formatters.durationSummary(ms: book.dto.totalDurationMs), systemImage: "clock")
                        Label(Formatters.fileSizeSummary(bytes: book.dto.totalBytes), systemImage: "internaldrive")
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    store.openBookInFinder(book)
                } label: {
                    Label("在 Finder 中打开本书", systemImage: "folder")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .help("在 Finder 中打开：\(book.dto.bookId)")
            }

            HStack(spacing: 8) {
                if book.hasCompleteIntros {
                    statusChip(
                        text: String(localized: "导读已齐全"),
                        color: .green,
                        systemImage: "checkmark.seal"
                    )
                    .help("含作者简介与全书概览")
                } else {
                    Button {
                        editingIntroBook = book
                    } label: {
                        statusChip(
                            text: String(localized: "补全导读"),
                            color: BrandPalette.clownfishOrange,
                            systemImage: "exclamationmark.circle"
                        )
                    }
                    .buttonStyle(.plain)
                }

                Text(voiceDetails)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help([voiceKind, book.modelId, book.speaker].compactMap { $0 }.joined(separator: " · "))

                if !book.dto.voiceVersions.isEmpty {
                    Text("另存 \(book.dto.voiceVersions.count) 种音色")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help(ListFormatter.localizedString(byJoining: book.dto.voiceVersions.map(\.label)))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func synthesisActionBar(_ book: LocalBookSummary) -> some View {
        let speakable = book.dto.chapters.filter { $0.sentenceCount > 0 }
        let chosenIds = speakable.map(\.id).filter { selectedChapterIds.contains($0) }
        let canResume = store.canResumeSynthesis(for: book)
        let canRunSynthesis = !store.isRunningTask && store.environmentStatus.canRunPipeline

        let synthesisButtons = HStack(spacing: 8) {
            Button {
                store.synthesizeBook(
                    book: book,
                    chapterIds: chosenIds,
                    voiceMode: voiceMode,
                    speakerOverride: effectiveSpeaker,
                    refAudioOverride: effectiveRef
                )
            } label: {
                Label(
                    chosenIds.isEmpty ? String(localized: "合成全书") : String(localized: "合成所选 \(chosenIds.count) 章"),
                    systemImage: "waveform.badge.plus"
                )
            }
            .buttonStyle(.borderedProminent)
            .tint(BrandPalette.clownfishOrange)
            .fixedSize()
            .disabled(!canRunSynthesis || speakable.isEmpty)

            Menu {
                if canResume {
                    Button("继续上次合成") {
                        store.resumeSynthesis(for: book)
                    }
                }

                Button("合成本次音色未完成的章节") {
                    store.synthesizeBook(
                        book: book,
                        chapterIds: speakable.map(\.id),
                        voiceMode: voiceMode,
                        speakerOverride: effectiveSpeaker,
                        refAudioOverride: effectiveRef,
                        missingOnly: true
                    )
                }
                .disabled(speakable.isEmpty)
            } label: {
                Text("继续合成")
            }
            .fixedSize()
            .disabled(!canRunSynthesis || (!canResume && speakable.isEmpty))
        }

        let managementButtons = HStack(spacing: 8) {
            Button {
                editingIntroBook = book
            } label: {
                Label("导读", systemImage: "text.book.closed")
            }
            .buttonStyle(.bordered)
            .fixedSize()
            .help("导读管理")

            Menu {
                Button {
                    if let base = URL(string: store.localConnectURL) {
                        NSWorkspace.shared.open(base.appendingPathComponent("books/\(book.bookDirURL.lastPathComponent)/preview.html"))
                    }
                } label: {
                    Label("打开图文预览", systemImage: "book")
                }
                .disabled(!store.isServerRunning)

                if store.hasAvailableSourceEpub(for: book), let source = book.sourceFile {
                    Button {
                        store.importBook(sourceURL: URL(fileURLWithPath: source), bookId: book.id,
                                         authorGender: book.dto.authorGender, refLang: "",
                                         autoGenerateIntro: false, refreshSource: true)
                    } label: {
                        Label("从原文件补回插图", systemImage: "photo.on.rectangle")
                    }
                    .disabled(!canRunSynthesis)
                }

                Button {
                    store.sampleVoices(
                        book: book,
                        voiceMode: voiceMode,
                        speakerOverride: effectiveSpeaker,
                        refAudioOverride: effectiveRef
                    )
                } label: {
                    Label("生成音色试听样本", systemImage: "ear")
                }
                .disabled(!canRunSynthesis)

                Button {
                    store.verifyBook(book)
                } label: {
                    Label("校验数据包结构", systemImage: "checkmark.shield")
                }
                .disabled(!canRunSynthesis)

                Divider()

                Button {
                    store.generateIntro(for: book, force: true)
                } label: {
                    Label(book.hasCompleteIntros ? String(localized: "联网重生成导读") : String(localized: "联网生成导读"), systemImage: "sparkles")
                }
                .disabled(!canRunSynthesis)
            } label: {
                Label("更多操作", systemImage: "ellipsis")
                    .labelStyle(.iconOnly)
                    .frame(height: 17)
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .help("更多操作")
        }

        return VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    synthesisButtons
                    Spacer(minLength: 0)
                    managementButtons
                }

                VStack(alignment: .leading, spacing: 8) {
                    synthesisButtons
                    managementButtons
                }
            }

            HStack(spacing: 8) {
                Label(effectiveConfigSummary, systemImage: "waveform")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(effectiveConfigSummary)

                Spacer(minLength: 0)

                Button {
                    showVoiceOverridePanel.toggle()
                } label: {
                    Label("本次音色", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(.link)
                .fixedSize()
                .popover(isPresented: $showVoiceOverridePanel, arrowEdge: .bottom) {
                    voiceOverridePanel(book)
                }
            }

            if !store.environmentStatus.canRunPipeline {
                Label("合成环境未就绪，请在「模型与配置」检查路径。", systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
    }

    private func voiceOverridePanel(_ book: LocalBookSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("本次合成音色")
                .font(.headline)

            Picker("配音方式", selection: $voiceMode) {
                Text("作者原声优先").tag(SynthesisVoiceMode.authorPreferred)
                Text("直接用预设音色").tag(SynthesisVoiceMode.preset)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            let defaultSpeaker = store.config.defaultSpeaker
            let defaultLabel = PipelineConfig.presetSpeakerLabel(defaultSpeaker) ?? defaultSpeaker
            Picker(voiceMode == .preset ? String(localized: "预设音色") : String(localized: "备用音色"), selection: speakerSelection) {
                Text("使用默认音色（\(defaultLabel)）").tag("")
                PresetSpeakerOptions()
                Text("手动输入音色名称…").tag(Self.manualSpeakerOption)
            }
            .pickerStyle(.menu)

            if isEnteringCustomSpeaker {
                TextField("音色名称", text: $speakerOverride)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("音色名称")
            }

            if showsAuthorVoiceOptions {
                HStack(spacing: 12) {
                    Text("参考音频")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 56, alignment: .leading)

                    TextField("留空自动查找作者原声", text: $refAudioOverride)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("参考音频文件路径")

                    Button("选择…") {
                        if let url = FilePanelHelper.pick(
                            title: String(localized: "选择作者原声参考音频"),
                            chooseDirectories: false,
                            chooseFiles: true,
                            allowedTypes: [.wav, .audio]
                        ) {
                            refAudioOverride = url.path
                        }
                    }
                    .fixedSize()

                    if !refAudioOverride.isEmpty {
                        Button("清除") {
                            refAudioOverride = ""
                        }
                        .fixedSize()
                    }
                }

                publicAuthorRecordingRow(book)
            }
        }
        .padding(14)
        .frame(width: 380)
    }

    private static let manualSpeakerOption = "__manual__"

    private var speakerSelection: Binding<String> {
        Binding {
            isEnteringCustomSpeaker ? Self.manualSpeakerOption : speakerOverride
        } set: { selection in
            isEnteringCustomSpeaker = selection == Self.manualSpeakerOption
            speakerOverride = isEnteringCustomSpeaker ? "" : selection
        }
    }

    private var effectiveConfigSummary: String {
        let speaker = effectiveSpeaker ?? store.config.defaultSpeaker
        let speakerText = PipelineConfig.presetSpeakerLabel(speaker) ?? speaker
        if voiceMode == .preset {
            return String(localized: "直接用预设音色 · \(speakerText)")
        }
        return String(localized: "\(store.config.ttsEngine.label) · 作者原声优先 · 备用音色 \(speakerText)")
    }

    private func publicAuthorRecordingRow(_ book: LocalBookSummary) -> some View {
        HStack(spacing: 12) {
            Text("公开原声")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .leading)

            if let recording = book.publicAuthorRecording {
                let track = LibraryAudioPlayer.Track(title: String(localized: "\(book.dto.author)的公开原声"), audioURL: recording.audioURL)
                let isCurrent = audioPlayer.playback?.track.id == track.id
                let isPlaying = isCurrent && audioPlayer.playback?.isPlaying == true

                Button {
                    audioPlayer.toggle(track)
                } label: {
                    Label(
                        isPlaying ? String(localized: "暂停") : (isCurrent ? String(localized: "继续试听") : String(localized: "试听")),
                        systemImage: isPlaying ? "pause.fill" : "play.fill"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()

                if let sourceURL = recording.sourceURL {
                    Link("查看来源", destination: sourceURL)
                        .font(.caption)
                        .fixedSize()
                }
            } else {
                let searching = store.taskProgress?.taskKind == .findAuthorVoice && store.taskProgress?.bookId == book.id
                Button(searching ? String(localized: "正在查找…") : String(localized: "查找公开原声")) {
                    store.findPublicAuthorVoice(for: book)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .disabled(store.isRunningTask || !store.environmentStatus.canRunPipeline)
            }
            Spacer()
        }
    }

    private func chaptersTableView(_ book: LocalBookSummary) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("章节目录")
                    .font(.subheadline.weight(.semibold))
                    .fixedSize()

                Text("已选 \(selectedChapterIds.count)/\(book.dto.totalChapters)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()

                Spacer(minLength: 0)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        chapterSelectionActions(book)
                    }
                    .fixedSize()
                    .buttonStyle(.link)

                    Menu("选择章节") {
                        chapterSelectionActions(book)
                    }
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            Divider()

            List(book.dto.chapters) { ch in
                let isGuide = ch.kind == "author_intro" || ch.kind == "overview"
                let isSelected = selectedChapterIds.contains(ch.id)
                HStack(spacing: 8) {
                    Toggle("选择\(ch.title)", isOn: Binding(
                        get: { selectedChapterIds.contains(ch.id) },
                        set: { checked in
                            if checked {
                                selectedChapterIds.insert(ch.id)
                            } else {
                                selectedChapterIds.remove(ch.id)
                            }
                        }
                    ))
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .fixedSize()

                    Text(Formatters.kindBadge(ch.kind))
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((isGuide ? BrandPalette.clownfishOrange : BrandPalette.oceanTeal).opacity(0.15))
                        .foregroundStyle(isGuide ? BrandPalette.clownfishOrange : BrandPalette.oceanTeal)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .frame(width: 34)

                    Text(ch.title)
                        .font(.callout.weight(isGuide ? .medium : .regular))
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(ch.title)

                    Text("\(ch.sentenceCount) 句")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 36, alignment: .trailing)
                        .fixedSize()

                    Label {
                        Text(ch.ready ? Formatters.chapterDuration(ms: ch.durationMs) : String(localized: "未合成"))
                    } icon: {
                        Image(systemName: ch.ready ? "checkmark.circle.fill" : "circle.dashed")
                            .foregroundStyle(ch.ready ? Color.green : .secondary)
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(ch.ready ? .primary : .secondary)
                    .frame(width: 66, alignment: .trailing)

                    chapterPlaybackButton(ch, book: book)
                        .frame(width: 26)
                }
                .padding(.vertical, 4)
                .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                .listRowBackground(isSelected ? BrandPalette.clownfishOrange.opacity(0.08) : Color.clear)
            }
            .listStyle(.plain)
        }
    }

    @ViewBuilder
    private func chapterSelectionActions(_ book: LocalBookSummary) -> some View {
        Button("全选") {
            selectedChapterIds = Set(book.dto.chapters.map(\.id))
        }
        Button("仅选默认音色未完成") {
            selectedChapterIds = Set(book.dto.chapters.filter { !$0.ready }.map(\.id))
        }
        Button("取消选择") {
            selectedChapterIds.removeAll()
        }
        .disabled(selectedChapterIds.isEmpty)
    }

    @ViewBuilder
    private func chapterPlaybackButton(_ chapter: RemoteChapterDTO, book: LocalBookSummary) -> some View {
        let activeSession = store.liveSynthesis.flatMap { session in
            session.bookId == book.id && session.chapterIds.contains(chapter.id) ? session : nil
        }
        if let audioURL = book.chapterAudioFiles[chapter.id],
           !audioPlayer.isPlayingLiveChapter(book.id, chapter.id) {
            let track = LibraryAudioPlayer.Track(title: chapter.title, audioURL: audioURL)
            let isCurrent = audioPlayer.playback?.track.id == track.id
            let isPlaying = isCurrent && audioPlayer.playback?.isPlaying == true
            let action = isPlaying ? String(localized: "暂停") : (isCurrent ? String(localized: "继续播放") : String(localized: "播放"))

            playbackIconButton(
                icon: isPlaying ? "pause.circle.fill" : "play.circle.fill",
                highlighted: isCurrent,
                help: action,
                accessibility: "\(action)\(chapter.title)"
            ) {
                audioPlayer.toggle(track)
            }
        } else {
            let isCurrent = audioPlayer.isPlayingLiveChapter(book.id, chapter.id)
            let isPlaying = isCurrent && audioPlayer.playback?.isPlaying == true
            let isWaiting = isCurrent && audioPlayer.waitingForAudio
            let action = isPlaying ? String(localized: "暂停") : (isCurrent ? String(localized: "继续播放") : String(localized: "边合成边听"))

            playbackIconButton(
                icon: isWaiting ? "clock" : (isPlaying ? "pause.circle.fill" : "play.circle"),
                highlighted: isCurrent,
                help: isWaiting ? String(localized: "正在准备下一句。点击暂停等待") : action,
                accessibility: "\(action)\(chapter.title)"
            ) {
                if isCurrent {
                    audioPlayer.toggleLivePlayback()
                } else if let session = activeSession ?? store.synthesizeBook(
                    book: book,
                    chapterIds: [chapter.id],
                    voiceMode: voiceMode,
                    speakerOverride: effectiveSpeaker,
                    refAudioOverride: effectiveRef
                ) {
                    audioPlayer.startLivePlayback(session: session, book: book, chapter: chapter)
                }
            }
            .disabled(!isCurrent && activeSession == nil && (store.isRunningTask || !store.environmentStatus.canRunPipeline))
        }
    }

    private func playbackIconButton(
        icon: String,
        highlighted: Bool,
        help: String,
        accessibility: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundStyle(highlighted ? BrandPalette.clownfishOrange : Color.accentColor)
                .frame(width: 26, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(accessibility)
    }

    private func statusChip(text: String, color: Color, systemImage: String) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(color)
        }
        .font(.caption2.weight(.medium))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.14))
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }
}
