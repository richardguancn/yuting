import AppKit
import AVFoundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

extension LocalHTTPServer.State {
    var statusColor: Color {
        switch self {
        case .running: return .green
        case .starting: return .orange
        case .failed: return .red
        case .stopped: return .gray
        }
    }
}

enum FilePanelHelper {
    @MainActor
    static func pick(
        title: String? = nil,
        chooseDirectories: Bool,
        chooseFiles: Bool,
        allowedTypes: [UTType]? = nil,
        initialDirectory: URL? = nil
    ) -> URL? {
        let panel = NSOpenPanel()
        if let title { panel.title = title }
        panel.canChooseDirectories = chooseDirectories
        panel.canChooseFiles = chooseFiles
        panel.allowsMultipleSelection = false
        if let allowedTypes { panel.allowedContentTypes = allowedTypes }
        if let initialDirectory { panel.directoryURL = initialDirectory }
        return panel.runModal() == .OK ? panel.url : nil
    }
}

struct CopyAddressButton: View {
    let value: String
    let onCopy: (String) -> Void
    @State private var copied = false

    var body: some View {
        Button {
            onCopy(value)
            copied = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        } label: {
            Label(
                copied ? String(localized: "已复制") : String(localized: "复制"),
                systemImage: copied ? "checkmark" : "doc.on.doc"
            )
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
}

/// 异步缩略图缓存：彻底消除 SwiftUI body 内同步 `NSImage(contentsOf:)` 阻塞主线程。
@MainActor
final class CoverThumbnailCache {
    static let shared = CoverThumbnailCache()
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 120
        c.totalCostLimit = 24 * 1024 * 1024
        return c
    }()

    func cachedImage(for url: URL, pixelMaxSize: Int) -> NSImage? {
        let key = "\(url.path)#\(pixelMaxSize)" as NSString
        return cache.object(forKey: key)
    }

    func loadImage(for url: URL, pixelMaxSize: Int) async -> NSImage? {
        let key = "\(url.path)#\(pixelMaxSize)" as NSString
        if let hit = cache.object(forKey: key) {
            return hit
        }
        return await Task.detached(priority: .userInitiated) { [cache] () -> NSImage? in
            let options: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: pixelMaxSize,
            ]
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cgImage = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else {
                return nil
            }
            let nsImg = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            let cost = cgImage.bytesPerRow * cgImage.height
            cache.setObject(nsImg, forKey: key, cost: cost)
            return nsImg
        }.value
    }
}

struct MacBookCoverThumbnail: View {
    let url: URL?
    let width: CGFloat
    let height: CGFloat
    @State private var loaded: NSImage?

    var body: some View {
        Group {
            if let img = loaded {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(BrandPalette.oceanTeal.opacity(0.15))
                    Image(systemName: "book.closed")
                        .foregroundStyle(BrandPalette.oceanTeal)
                }
                .frame(width: width, height: height)
            }
        }
        .task(id: url) {
            guard let url else {
                loaded = nil
                return
            }
            let maxPx = Int(max(width, height) * 2)
            if let hit = CoverThumbnailCache.shared.cachedImage(for: url, pixelMaxSize: maxPx) {
                loaded = hit
                return
            }
            loaded = await CoverThumbnailCache.shared.loadImage(for: url, pixelMaxSize: maxPx)
        }
    }
}

/// 独立控制台子视图：隔离每秒/每句高频刷新的 `taskProgress` 与 `taskLogs`，避免连带重绘书目列表与封面。
struct TaskConsolePane: View {
    @ObservedObject var store: AppStore
    @Binding var isExpanded: Bool

    private static let completedLogPrefixes = [
        "=== 完成", "=== Completed", "=== 完了", "=== 완료",
        "=== Completado", "=== Terminé", "=== Fertig", "=== Concluído", "=== Completato",
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .frame(width: 10)

                        if let prog = store.taskProgress {
                            let book = store.books.first { $0.id == prog.bookId }
                            let taskTitle = "\(prog.taskKind.displayName) · \(book?.dto.title ?? prog.bookId)"
                            let chapter = book?.dto.chapters.first { $0.id == prog.chapterId }
                            let details = [chapter?.title, prog.previewText]
                                .compactMap { $0 }
                                .filter { !$0.isEmpty }
                                .joined(separator: " · ")

                            ProgressView().controlSize(.small)
                            Text(taskTitle)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .help(taskTitle)
                                .layoutPriority(1)

                            if prog.total > 0 {
                                ProgressView(value: prog.fraction)
                                    .frame(width: 84)
                                    .tint(BrandPalette.clownfishOrange)
                                    .accessibilityLabel("任务进度")
                                Text("\(prog.current)/\(prog.total)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                            }

                            Text(details)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .help(details)
                        } else {
                            Image(systemName: "terminal")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(store.lastTaskSummary ?? String(localized: "任务日志"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(isExpanded ? String(localized: "收起任务日志") : String(localized: "展开任务日志"))

                if store.taskProgress != nil {
                    Button("停止任务") {
                        store.cancelCurrentTask()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                    .fixedSize()
                } else if !store.taskLogs.isEmpty {
                    Button("复制日志") {
                        store.copyToPasteboard(store.taskLogs.map(\.text).joined(separator: "\n"))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()

                    Button("清空") {
                        store.clearTaskLogs()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 36)

            if isExpanded {
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(store.taskLogs) { item in
                                Text(item.text)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(lineColor(item.text))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(item.id)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    }
                    .frame(height: 145)
                    .defaultScrollAnchor(.bottom)
                    .onChange(of: store.taskLogs.last?.id) { _, lastId in
                        if let lastId {
                            proxy.scrollTo(lastId, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func lineColor(_ line: String) -> Color {
        let errTag = String(localized: "[错误]")
        if line.hasPrefix("✕") || line.contains("[错误]") || line.contains(errTag) { return .red }
        if line.hasPrefix("✓") || Self.completedLogPrefixes.contains(where: { line.hasPrefix($0) }) { return .green }
        if line.hasPrefix("▶") || line.hasPrefix("===") || line.hasPrefix("■") { return BrandPalette.clownfishOrange }
        return .primary
    }
}

@MainActor
final class LibraryAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    private struct Clip: Decodable {
        let file: String
        let beforeMs: Int
        let afterMs: Int
    }

    private struct LivePlayback {
        let session: LiveSynthesisSession
        let chapterId: String
        let cacheDirectory: URL
        var clips: [Clip]?
        var nextIndex = 0
        var previousPauseMs = 0
    }

    struct Track: Identifiable {
        var id: URL { audioURL }
        let title: String
        let audioURL: URL
    }

    struct Playback {
        let track: Track
        var isPlaying: Bool
    }

    @Published private(set) var playback: Playback?
    @Published private(set) var waitingForAudio = false
    @Published var failedTrack: Track?
    private var player: AVAudioPlayer?
    private var live: LivePlayback?
    private var waitTask: Task<Void, Never>?

    var isLivePlayback: Bool { live != nil }

    func isPlayingLiveChapter(_ bookId: String, _ chapterId: String) -> Bool {
        live?.session.bookId == bookId && live?.chapterId == chapterId
    }

    func startLivePlayback(session: LiveSynthesisSession, book: LocalBookSummary, chapter: RemoteChapterDTO) {
        guard URL(fileURLWithPath: chapter.id).lastPathComponent == chapter.id,
              chapter.id != ".", chapter.id != ".." else { return }
        stop()
        let index = session.directory.appendingPathComponent(chapter.id).appendingPathExtension("json")
        let cache = book.bookDirURL.appendingPathComponent(".cache_wav", isDirectory: true)
            .appendingPathComponent(chapter.id, isDirectory: true)
        live = LivePlayback(session: session, chapterId: chapter.id, cacheDirectory: cache)
        playback = Playback(track: Track(title: chapter.title, audioURL: index), isPlaying: true)
        continueLivePlayback()
    }

    func toggleLivePlayback() {
        guard let track = playback?.track else { return }
        if playback?.isPlaying == true {
            player?.pause()
            playback?.isPlaying = false
            waitTask?.cancel()
            waitingForAudio = false
        } else {
            playback?.isPlaying = true
            if let player {
                if !player.play() { fail(track) }
            } else {
                continueLivePlayback()
            }
        }
    }

    func toggle(_ track: Track) {
        if playback?.track.id == track.id, let player {
            if player.isPlaying {
                player.pause()
                playback?.isPlaying = false
            } else if player.play() {
                playback?.isPlaying = true
            } else {
                fail(track)
            }
            return
        }

        stop()
        do {
            let player = try AVAudioPlayer(contentsOf: track.audioURL)
            player.delegate = self
            guard player.play() else {
                fail(track)
                return
            }
            self.player = player
            playback = Playback(track: track, isPlaying: true)
        } catch {
            fail(track)
        }
    }

    func stop() {
        waitTask?.cancel()
        waitTask = nil
        player?.stop()
        player = nil
        live = nil
        waitingForAudio = false
        playback = nil
    }

    private func continueLivePlayback() {
        waitTask?.cancel()
        waitTask = Task { @MainActor [weak self] in
            var transientFailures = 0
            while !Task.isCancelled {
                guard let self, let track = playback?.track,
                      playback?.isPlaying == true, let current = live else { return }

                // 容忍 Python 写盘中间态，最多连续重试 5 次（~900ms）后才判失败
                if current.clips == nil,
                   let data = try? Data(contentsOf: track.audioURL) {
                    if let clips = try? JSONDecoder().decode([Clip].self, from: data) {
                        live?.clips = clips
                        transientFailures = 0
                    } else {
                        transientFailures += 1
                        if transientFailures >= 5 {
                            fail(track)
                            return
                        }
                    }
                }

                if let clips = live?.clips {
                    guard current.nextIndex < clips.count else {
                        stop()
                        return
                    }
                    let clip = clips[current.nextIndex]
                    guard URL(fileURLWithPath: clip.file).lastPathComponent == clip.file,
                          clip.file.hasSuffix(".wav") else {
                        fail(track)
                        return
                    }
                    let url = current.cacheDirectory.appendingPathComponent(clip.file)
                    if FileManager.default.fileExists(atPath: url.path) {
                        waitingForAudio = false
                        let pauseMs = max(0, current.previousPauseMs) + max(0, clip.beforeMs)
                        if pauseMs > 0 {
                            try? await Task.sleep(for: .milliseconds(pauseMs))
                        }
                        guard !Task.isCancelled, playback?.track.id == track.id,
                              playback?.isPlaying == true else { return }
                        do {
                            let next = try AVAudioPlayer(contentsOf: url)
                            next.delegate = self
                            guard next.play() else {
                                fail(track)
                                return
                            }
                            player = next
                            live?.nextIndex += 1
                            live?.previousPauseMs = clip.afterMs
                            return
                        } catch {
                            transientFailures += 1
                            if transientFailures >= 5 {
                                fail(track)
                                return
                            }
                        }
                    }
                }

                guard !current.session.finished else {
                    stop()
                    return
                }
                waitingForAudio = true
                try? await Task.sleep(for: .milliseconds(180))
            }
        }
    }

    private func fail(_ track: Track) {
        stop()
        failedTrack = track
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        finish(player, successfully: flag)
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        finish(player, successfully: false)
    }

    private nonisolated func finish(_ player: AVAudioPlayer, successfully: Bool) {
        Task { @MainActor [weak self, weak player] in
            guard let self, let player, self.player === player, let track = playback?.track else { return }

            if successfully {
                if isLivePlayback {
                    self.player = nil
                    if playback?.isPlaying == true { continueLivePlayback() }
                } else {
                    stop()
                }
            } else {
                fail(track)
            }
        }
    }
}
