import AVFoundation
import Combine
import Foundation
import MediaPlayer
import UIKit

enum SleepTimerOption: Equatable, Identifiable {
    case off
    case minutes(Int)
    case endOfChapter

    var id: String {
        switch self {
        case .off: return "off"
        case .minutes(let m): return "min_\(m)"
        case .endOfChapter: return "eoc"
        }
    }

    var title: String {
        switch self {
        case .off: return String(localized: "不开启")
        case .minutes(let m): return String(localized: "\(m) 分钟后")
        case .endOfChapter: return String(localized: "播完本章")
        }
    }
}

@MainActor
final class PlaybackProgressModel: ObservableObject {
    @Published private(set) var currentMs: Int = 0
    @Published private(set) var currentSecond: Int = 0
    @Published private(set) var durationMs: Int = 0

    func reset(currentMs: Int, durationMs: Int) {
        let clamped = max(0, currentMs)
        self.durationMs = max(0, durationMs)
        self.currentMs = clamped
        self.currentSecond = clamped / 1000
    }

    func update(currentMs: Int, durationMs: Int? = nil, force: Bool = false) {
        let clamped = max(0, currentMs)
        let sec = clamped / 1000
        if let durationMs, durationMs > 0, self.durationMs != durationMs {
            self.durationMs = durationMs
        }
        if force || sec != self.currentSecond || abs(clamped - self.currentMs) >= 200 {
            self.currentMs = clamped
            self.currentSecond = sec
        }
    }
}

/// 独立睡眠倒计时模型：防止开启定时后每秒 1 次全 App 视图重绘。
@MainActor
final class SleepTimerModel: ObservableObject {
    @Published var remainingSeconds: Int?
}

@MainActor
final class AudioPlayerManager: ObservableObject {
    @Published private(set) var currentBook: BookManifest?
    @Published private(set) var currentChapter: ChapterMeta?
    @Published private(set) var alignment: ChapterAlignment?
    @Published private(set) var flattenedSentences: [SentenceItem] = []
    @Published private(set) var activeSentenceId: String?
    @Published private(set) var activeSentenceText: String?
    @Published private(set) var isPlaying: Bool = false
    @Published private var voiceSelections =
        UserDefaults.standard.dictionary(forKey: "yuting.bookVoiceSelections") as? [String: String] ?? [:]
    @Published var playbackRate: Float = 1.0 {
        didSet {
            settings?.syncPlaybackRate(playbackRate)
            if #available(iOS 16.0, *) {
                player?.defaultRate = playbackRate
            }
            if isPlaying {
                player?.rate = playbackRate
            }
            updateNowPlayingInfo()
        }
    }
    @Published var sleepTimer: SleepTimerOption = .off {
        didSet { configureSleepTimer() }
    }
    @Published var recentlyFinishedBook: BookManifest?

    /// 独立进度与定时模型，防止高频时间更新触发书架、阅读正文和设置面板整树重绘。
    let progress = PlaybackProgressModel()
    let sleepTimerModel = SleepTimerModel()

    var currentMs: Int { progress.currentMs }
    var durationMs: Int { progress.durationMs }
    var sleepRemainingSeconds: Int? { sleepTimerModel.remainingSeconds }

    private var player: AVPlayer?
    private nonisolated(unsafe) var timeObserverToken: Any?
    private var endObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var routeObserver: NSObjectProtocol?
    private var sleepCountdownTimer: Timer?
    private var lastProgressSaveTime: Date = .distantPast
    private var lastListeningWallTime: Date?
    private var accumulatedWallSeconds: Double = 0
    private var chapterMarkedCompleted = false
    private var activeSentenceIndex: Int?
    private var isSeeking = false
    private var seekGeneration: Int = 0
    private var loadGeneration: Int = 0

    private weak var library: BookLibraryStore?
    private weak var settings: ReadingSettingsStore?
    private weak var stats: ReadingStatsStore?
    private var artworkCache: MPMediaItemArtwork?

    init() {
        AudioSessionCoordinator.shared.ensureMode(.playback)
        setupRemoteCommands()
        observeSystemEvents()
    }

    deinit {
        if let token = timeObserverToken {
            player?.removeTimeObserver(token)
        }
    }

    func attach(library: BookLibraryStore, settings: ReadingSettingsStore, stats: ReadingStatsStore? = nil) {
        self.library = library
        self.settings = settings
        self.stats = stats
        self.playbackRate = settings.isChildModeEnabled ? settings.childPlaybackRate : settings.playbackRate
    }

    private func observeSystemEvents() {
        let nc = NotificationCenter.default
        interruptionObserver = nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let info = note.userInfo,
                  let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }
            let shouldResume: Bool
            if type == .ended,
               let optVal = info[AVAudioSessionInterruptionOptionKey] as? UInt {
                shouldResume = AVAudioSession.InterruptionOptions(rawValue: optVal).contains(.shouldResume)
            } else {
                shouldResume = false
            }
            Task { @MainActor [weak self] in
                if type == .began {
                    self?.pause()
                } else if type == .ended && shouldResume {
                    AudioSessionCoordinator.shared.ensureMode(.playback, force: true) { [weak self] in
                        self?.play()
                    }
                }
            }
        }

        routeObserver = nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let reasonVal = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonVal),
                  reason == .oldDeviceUnavailable else { return }
            Task { @MainActor [weak self] in
                self?.pause()
            }
        }
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.play() }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }

        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(seconds: -15) }
            return .success
        }

        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(seconds: 15) }
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in _ = self?.playNextChapter() }
            return .success
        }

        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in _ = self?.playPreviousChapter() }
            return .success
        }

        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let ms = Int(posEvent.positionTime * 1000.0)
            Task { @MainActor in self?.seek(toMs: ms, autoPlay: nil) }
            return .success
        }
    }

    func selectedVoice(for book: BookManifest) -> String {
        guard let preferred = voiceSelections[book.bookId],
              library?.downloadedVoiceVersions(for: book).contains(where: { $0.id == preferred }) == true else {
            return BookManifest.originalVoiceId
        }
        return preferred
    }

    func chapters(for book: BookManifest) -> [ChapterMeta] {
        book.chapters(forVoice: selectedVoice(for: book))
    }

    func selectVoice(_ id: String, for book: BookManifest) {
        guard id != selectedVoice(for: book), let library,
              id == BookManifest.originalVoiceId || library.downloadedVoiceVersions(for: book).contains(where: { $0.id == id }) else {
            return
        }
        voiceSelections[book.bookId] = id
        UserDefaults.standard.set(voiceSelections, forKey: "yuting.bookVoiceSelections")
        guard currentBook?.bookId == book.bookId, let oldChapter = currentChapter,
              let chapter = chapters(for: book).first(where: { $0.id == oldChapter.id }) else { return }

        let sentence = ChapterAlignment.findActiveSentence(in: flattenedSentences, atMs: currentMs)
        let updatedAlignment = library.loadAlignment(bookId: book.bookId, chapter: chapter)
        let matchingSentence = updatedAlignment?.flattenedSentences().first { $0.id == sentence?.id }
        let relativePosition = durationMs == 0 ? 0 : Double(currentMs) / Double(durationMs)
        let startMs = matchingSentence?.startMs ?? Int(relativePosition * Double(chapter.durationMs))
        loadChapter(book: book, chapter: chapter, startMs: startMs, autoPlay: isPlaying, preloadedAlignment: updatedAlignment)
    }

    func openBook(_ book: BookManifest, autoPlay: Bool = false) {
        let chapters = chapters(for: book)
        if currentBook?.bookId == book.bookId, let ch = currentChapter {
            currentBook = book
            let latestChapter = chapters.first(where: { $0.id == ch.id }) ?? ch
            let isNowReady = library?.isChapterDownloaded(bookId: book.bookId, chapter: latestChapter) ?? false
            if (player == nil || alignment == nil) && isNowReady {
                let saved = settings?.progress(for: book.bookId)
                let startMs = (saved?.chapterId == latestChapter.id) ? (saved?.positionMs ?? 0) : 0
                loadChapter(book: book, chapter: latestChapter, startMs: startMs, autoPlay: autoPlay)
            } else if latestChapter != ch {
                loadChapter(book: book, chapter: latestChapter, startMs: currentMs, autoPlay: autoPlay || isPlaying)
            } else if autoPlay {
                play()
            }
            return
        }

        let saved = settings?.progress(for: book.bookId)
        let readable = chapters.filter { library?.isChapterReadable(bookId: book.bookId, chapter: $0) == true }
        let playable = autoPlay ? readable.filter { library?.isChapterDownloaded(bookId: book.bookId, chapter: $0) == true } : readable
        let targetChapter = playable.first(where: { $0.id == saved?.chapterId })
            ?? playable.first
            ?? readable.first
            ?? chapters.first

        guard let chapter = targetChapter else { return }
        let startMs = (saved?.chapterId == chapter.id) ? (saved?.positionMs ?? 0) : 0
        loadChapter(book: book, chapter: chapter, startMs: startMs, autoPlay: autoPlay)
    }

    func openBook(
        _ book: BookManifest, chapterId: String, startMs: Int, sentenceId: String? = nil, autoPlay: Bool = false
    ) {
        if let targetChapter = chapters(for: book).first(where: { $0.id == chapterId }) {
            let preloaded = sentenceId != nil ? library?.loadAlignment(bookId: book.bookId, chapter: targetChapter) : nil
            let position: Int
            if let sentenceId,
               let matching = preloaded?.flattenedSentences().first(where: { $0.id == sentenceId }) {
                position = matching.startMs
            } else {
                position = startMs
            }
            if currentBook?.bookId == book.bookId, currentChapter == targetChapter, player != nil {
                seek(toMs: position, autoPlay: autoPlay)
            } else {
                loadChapter(
                    book: book,
                    chapter: targetChapter,
                    startMs: position,
                    autoPlay: autoPlay,
                    preloadedAlignment: preloaded,
                    preferredSentenceId: sentenceId
                )
            }
        } else {
            openBook(book, autoPlay: autoPlay)
        }
    }

    /// 局域网同步更新书籍后，刷新当前正打开书籍的元数据、对齐文本与播放器资源，避免音文不一致。
    func refreshBook(_ updatedBook: BookManifest) {
        guard currentBook?.bookId == updatedBook.bookId else { return }
        currentBook = updatedBook
        guard let ch = currentChapter,
              let latestChapter = chapters(for: updatedBook).first(where: { $0.id == ch.id }),
              let library else { return }

        let latestAlignment = library.loadAlignment(bookId: updatedBook.bookId, chapter: latestChapter)
        let isDownloaded = library.isChapterDownloaded(bookId: updatedBook.bookId, chapter: latestChapter)
        let alignmentChanged = latestAlignment != alignment
        let audioNeedsReload = (player == nil && isDownloaded) || latestChapter != ch

        if alignmentChanged || audioNeedsReload {
            loadChapter(
                book: updatedBook,
                chapter: latestChapter,
                startMs: currentMs,
                autoPlay: isPlaying,
                preloadedAlignment: latestAlignment
            )
        } else {
            currentChapter = latestChapter
        }
    }

    func loadChapter(
        book: BookManifest,
        chapter: ChapterMeta,
        startMs: Int = 0,
        autoPlay: Bool = true,
        preloadedAlignment: ChapterAlignment? = nil,
        preferredSentenceId: String? = nil
    ) {
        guard let library else { return }
        let chapter = chapters(for: book).first(where: { $0.id == chapter.id }) ?? chapter
        teardownPlayer()

        loadGeneration &+= 1
        let activeLoadGen = loadGeneration

        if currentBook?.bookId != book.bookId {
            if let img = library.coverImage(for: book) {
                artworkCache = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
            } else {
                artworkCache = nil
            }
        }

        currentBook = book
        currentChapter = chapter
        chapterMarkedCompleted = false
        let resolvedAlignment = preloadedAlignment ?? library.loadAlignment(bookId: book.bookId, chapter: chapter)
        alignment = resolvedAlignment
        flattenedSentences = resolvedAlignment?.flattenedSentences() ?? []
        activeSentenceIndex = nil
        let initialDurationMs = chapter.durationMs > 0 ? max(chapter.durationMs, resolvedAlignment?.durationMs ?? 0) : 0

        let audioURL = library.audioURL(bookId: book.bookId, chapter: chapter)
        guard chapter.durationMs > 0, FileManager.default.fileExists(atPath: audioURL.path) else {
            progress.reset(currentMs: 0, durationMs: initialDurationMs)
            if let preferredSentenceId,
               let idx = flattenedSentences.firstIndex(where: { $0.id == preferredSentenceId }) {
                updateActiveSentence(index: idx)
            } else {
                updateActiveSentence(index: flattenedSentences.isEmpty ? nil : 0)
            }
            return
        }

        progress.reset(currentMs: 0, durationMs: initialDurationMs)

        let asset = AVURLAsset(
            url: audioURL,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
        let item = AVPlayerItem(asset: asset)
        let newPlayer = AVPlayer(playerItem: item)
        if #available(iOS 16.0, *) {
            newPlayer.defaultRate = playbackRate
        }
        self.player = newPlayer

        Task { @MainActor [weak self] in
            guard let self, self.loadGeneration == activeLoadGen else { return }
            if let cmDur = try? await asset.load(.duration),
               cmDur.isNumeric,
               cmDur.seconds.isFinite,
               cmDur.seconds > 0 {
                let exactMs = Int(round(cmDur.seconds * 1000.0))
                if exactMs > 0 {
                    self.progress.update(currentMs: self.progress.currentMs, durationMs: exactMs)
                }
            }
        }

        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserverToken = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] cmTime in
            let ms = max(0, Int((cmTime.seconds.isFinite ? cmTime.seconds : 0) * 1000.0))
            MainActor.assumeIsolated {
                self?.handleTimeTick(ms: ms)
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleChapterFinished() }
        }

        let clampedStart = min(max(0, startMs), max(0, initialDurationMs - 500))
        seek(toMs: clampedStart, autoPlay: autoPlay)
    }

    private func teardownPlayer() {
        if let token = timeObserverToken, let p = player {
            p.removeTimeObserver(token)
        }
        timeObserverToken = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if player != nil {
            flushListeningStats(forceFlush: true)
            persistProgress(notifyUI: true)
        }
        player?.pause()
        player = nil
        isPlaying = false
        isSeeking = false
        lastListeningWallTime = nil
    }

    func play() {
        guard let player else { return }
        AudioSessionCoordinator.shared.ensureMode(.playback)
        if #available(iOS 16.0, *) {
            player.defaultRate = playbackRate
        }
        if player.timeControlStatus != .playing {
            player.playImmediately(atRate: playbackRate)
        } else {
            player.rate = playbackRate
        }
        isPlaying = true
        lastListeningWallTime = Date()
        updateNowPlayingInfo()
    }

    func pause() {
        flushListeningStats(forceFlush: true)
        player?.pause()
        isPlaying = false
        lastListeningWallTime = nil
        persistProgress(notifyUI: true)
        updateNowPlayingInfo()
    }

    func togglePlayPause() {
        isPlaying ? pause() : play()
    }

    func seek(toMs ms: Int, autoPlay: Bool? = nil) {
        let clamped = min(max(0, ms), max(0, durationMs))
        seekGeneration &+= 1
        let gen = seekGeneration
        isSeeking = true

        progress.update(currentMs: clamped, force: true)
        let targetIdx = YuTingTimeline.findActiveSentenceIndex(in: flattenedSentences, atMs: clamped)
        updateActiveSentence(index: targetIdx)

        let targetTime = CMTime(seconds: Double(clamped) / 1000.0, preferredTimescale: 600)
        guard let player else {
            isSeeking = false
            if let autoPlay {
                autoPlay ? play() : pause()
            }
            return
        }

        player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.seekGeneration == gen else { return }
                self.isSeeking = false
                if let autoPlay {
                    autoPlay ? self.play() : self.pause()
                } else {
                    self.updateNowPlayingInfo()
                }
            }
        }
        persistProgress(notifyUI: true)
    }

    func seekToSentence(_ sentence: SentenceItem, autoPlay: Bool = true) {
        seek(toMs: sentence.startMs, autoPlay: autoPlay)
    }

    func replayCurrentSentence() {
        if let idx = activeSentenceIndex, flattenedSentences.indices.contains(idx) {
            seekToSentence(flattenedSentences[idx], autoPlay: true)
        } else if let first = flattenedSentences.first {
            seekToSentence(first, autoPlay: true)
        }
    }

    func playPreviousSentence() {
        guard !flattenedSentences.isEmpty else {
            _ = playPreviousChapter()
            return
        }
        let currentIdx = activeSentenceIndex ?? 0
        if currentIdx > 0 {
            seekToSentence(flattenedSentences[currentIdx - 1], autoPlay: true)
        } else {
            _ = playPreviousChapter()
        }
    }

    func playNextSentence() {
        guard !flattenedSentences.isEmpty else {
            _ = playNextChapter()
            return
        }
        let currentIdx = activeSentenceIndex ?? -1
        if currentIdx + 1 < flattenedSentences.count {
            seekToSentence(flattenedSentences[currentIdx + 1], autoPlay: true)
        } else {
            _ = playNextChapter()
        }
    }

    func skip(seconds: Int) {
        seek(toMs: currentMs + seconds * 1000)
    }

    func flushProgressToUI() {
        persistProgress(notifyUI: true)
    }

    func playNextChapter() -> Bool {
        guard let next = nextDownloadedChapter() else { return false }
        if let book = currentBook {
            loadChapter(book: book, chapter: next, startMs: 0, autoPlay: true)
            return true
        }
        return false
    }

    func playPreviousChapter() -> Bool {
        guard let book = currentBook, let ch = currentChapter, let library else { return false }
        let chapters = chapters(for: book)
        guard let idx = chapters.firstIndex(where: { $0.id == ch.id }), idx > 0 else { return false }
        let prevCandidates = chapters[..<idx].reversed()
        if let prev = prevCandidates.first(where: { library.isChapterDownloaded(bookId: book.bookId, chapter: $0) }) {
            loadChapter(book: book, chapter: prev, startMs: 0, autoPlay: true)
            return true
        }
        return false
    }

    private func nextDownloadedChapter() -> ChapterMeta? {
        guard let book = currentBook, let ch = currentChapter, let library else { return nil }
        let chapters = chapters(for: book)
        guard let idx = chapters.firstIndex(where: { $0.id == ch.id }) else { return nil }
        return chapters[(idx + 1)...].first { library.isChapterDownloaded(bookId: book.bookId, chapter: $0) }
    }

    private func handleTimeTick(ms: Int) {
        guard !isSeeking, isPlaying else { return }
        let clampedMs = min(max(0, ms), max(0, durationMs))
        progress.update(currentMs: clampedMs)

        let now = Date()
        if let lastWall = lastListeningWallTime {
            let delta = now.timeIntervalSince(lastWall)
            if delta > 0 && delta <= 2.0 {
                accumulatedWallSeconds += delta
                let whole = Int(accumulatedWallSeconds)
                if whole >= 1, let book = currentBook {
                    accumulatedWallSeconds -= Double(whole)
                    stats?.recordListening(book: book, seconds: whole)
                }
            }
        }
        lastListeningWallTime = now

        if durationMs > 5000, !chapterMarkedCompleted, clampedMs >= Int(Double(durationMs) * 0.95) {
            markCurrentChapterCompleted(forceAsBookLast: false)
        }

        let hitIdx = YuTingTimeline.findActiveSentenceIndex(in: flattenedSentences, atMs: clampedMs)
        updateActiveSentence(index: hitIdx)
        if now.timeIntervalSince(lastProgressSaveTime) >= 3.0 {
            persistProgress(notifyUI: false)
            updateNowPlayingInfo()
        }
    }

    private func updateActiveSentence(index: Int?) {
        activeSentenceIndex = index
        let sentence = index.flatMap { flattenedSentences.indices.contains($0) ? flattenedSentences[$0] : nil }
        let newId = sentence?.id
        let newText = sentence?.displayText
        guard newId != activeSentenceId || newText != activeSentenceText else { return }
        activeSentenceId = newId
        activeSentenceText = newText
        if settings?.lockScreenLyricsEnabled == true {
            updateNowPlayingInfo()
        }
    }

    func refreshNowPlayingInfo() {
        updateNowPlayingInfo()
    }

    private func handleChapterFinished() {
        flushListeningStats(forceFlush: true)
        persistProgress(notifyUI: true)
        let hasNext = nextDownloadedChapter() != nil
        markCurrentChapterCompleted(forceAsBookLast: !hasNext)

        if sleepTimer == .endOfChapter {
            sleepTimer = .off
            pause()
            return
        }
        if !playNextChapter() {
            pause()
        }
    }

    private func markCurrentChapterCompleted(forceAsBookLast: Bool) {
        guard let book = currentBook, let ch = currentChapter, let library else { return }
        chapterMarkedCompleted = true
        let activeChapters = chapters(for: book)
        let downloadedIds = Set(
            activeChapters
                .filter { library.isChapterDownloaded(bookId: book.bookId, chapter: $0) }
                .map(\.id)
        )
        let isBookLast = forceAsBookLast || (activeChapters.last?.id == ch.id)
        let newlyFinished = stats?.markChapterCompleted(
            book: book,
            chapterId: ch.id,
            downloadedChapterIds: downloadedIds,
            isLastChapter: isBookLast
        ) ?? false
        if newlyFinished {
            recentlyFinishedBook = book
        }
    }

    private func flushListeningStats(forceFlush: Bool) {
        if let lastWall = lastListeningWallTime, isPlaying {
            let delta = Date().timeIntervalSince(lastWall)
            if delta > 0 && delta <= 5.0 {
                accumulatedWallSeconds += delta
            }
        }
        lastListeningWallTime = isPlaying ? Date() : nil

        let whole = Int(accumulatedWallSeconds)
        if whole >= 1, let book = currentBook {
            accumulatedWallSeconds -= Double(whole)
            stats?.recordListening(book: book, seconds: whole)
        }
        if forceFlush {
            stats?.flush()
        }
    }

    private func persistProgress(notifyUI: Bool) {
        guard let book = currentBook, let ch = currentChapter else { return }
        lastProgressSaveTime = Date()
        settings?.saveProgress(
            bookId: book.bookId,
            chapterId: ch.id,
            positionMs: progress.currentMs,
            notifyUI: notifyUI
        )
    }

    private func configureSleepTimer() {
        sleepCountdownTimer?.invalidate()
        sleepCountdownTimer = nil
        sleepTimerModel.remainingSeconds = nil

        if case .minutes(let mins) = sleepTimer {
            sleepTimerModel.remainingSeconds = mins * 60
            sleepCountdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let rem = self.sleepTimerModel.remainingSeconds else { return }
                    if rem <= 1 {
                        self.sleepTimerModel.remainingSeconds = nil
                        self.sleepTimer = .off
                        self.pause()
                    } else {
                        self.sleepTimerModel.remainingSeconds = rem - 1
                    }
                }
            }
        }
    }

    private func updateNowPlayingInfo() {
        guard let book = currentBook, let ch = currentChapter else { return }
        let useLyrics = settings?.lockScreenLyricsEnabled == true
        let lyric = activeSentenceText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title: String
        let artist: String
        let albumTitle: String

        if useLyrics, let lyric, !lyric.isEmpty {
            title = lyric
            artist = "\(book.title) · \(ch.title)"
            albumTitle = book.author
        } else {
            title = ch.title
            albumTitle = book.title
            artist = book.author
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyAlbumTitle: albumTitle,
            MPMediaItemPropertyArtist: artist,
            MPMediaItemPropertyPlaybackDuration: Double(durationMs) / 1000.0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(currentMs) / 1000.0,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(playbackRate) : 0.0,
        ]
        if let artworkCache {
            info[MPMediaItemPropertyArtwork] = artworkCache
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
