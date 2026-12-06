import SwiftUI

/// 成人阅读底栏。
struct ReaderAdultBottomBar: View {
    @ObservedObject var player: AudioPlayerManager
    let showSubtitleBar: Bool
    let activeSentence: SentenceItem?
    let shouldShowReturnButton: Bool
    let onSwitchToLyrics: () -> Void
    let onReturnToActive: () -> Void
    let onFollowPlayback: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            if showSubtitleBar, let sentence = activeSentence {
                Button {
                    if shouldShowReturnButton {
                        onReturnToActive()
                    } else {
                        onSwitchToLyrics()
                    }
                } label: {
                    PlayerInlineSubtitleBar(sentence: sentence, progress: player.progress)
                }
                .buttonStyle(.plain)
            }

            PlaybackProgressBarView(
                progress: player.progress,
                sleepTimer: player.sleepTimerModel,
                onSeek: { targetMs in
                    onFollowPlayback()
                    player.seek(toMs: targetMs)
                }
            )

            HStack {
                Button {
                    onFollowPlayback()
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

                PlayPauseCircleButton(isPlaying: player.isPlaying, size: 50, iconFont: .title3) {
                    player.togglePlayPause()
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
                    onFollowPlayback()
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
}

/// 儿童跟读模式底栏（大按钮 + 逐句控制）。
struct ReaderChildBottomBar: View {
    @ObservedObject var player: AudioPlayerManager
    let onFollowPlayback: () -> Void

    private static let childRates: [Float] = [0.75, 0.85, 1.0]

    var body: some View {
        VStack(spacing: 10) {
            PlaybackProgressBarView(
                progress: player.progress,
                sleepTimer: player.sleepTimerModel,
                onSeek: { targetMs in
                    onFollowPlayback()
                    player.seek(toMs: targetMs)
                }
            )

            HStack(spacing: 12) {
                ChildDeckActionButton(icon: "backward.fill", title: String(localized: "上一句"), foreground: .primary) {
                    onFollowPlayback()
                    player.playPreviousSentence()
                }

                ChildDeckActionButton(icon: "arrow.counterclockwise", title: String(localized: "重读本句"), foreground: BrandPalette.oceanTeal) {
                    onFollowPlayback()
                    player.replayCurrentSentence()
                }

                PlayPauseCircleButton(isPlaying: player.isPlaying, size: 58, iconFont: .title2.weight(.bold)) {
                    player.togglePlayPause()
                }

                ChildDeckActionButton(icon: "forward.fill", title: String(localized: "下一句"), foreground: .primary) {
                    onFollowPlayback()
                    player.playNextSentence()
                }

                Button {
                    let curIdx = Self.childRates.firstIndex(where: { abs($0 - player.playbackRate) < 0.03 }) ?? 1
                    player.playbackRate = Self.childRates[(curIdx + 1) % Self.childRates.count]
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

private struct ChildDeckActionButton: View {
    let icon: String
    let title: String
    let foreground: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.title3)
                Text(title)
                    .font(.caption2.weight(.medium))
            }
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
    }
}

struct PlayerInlineSubtitleBar: View {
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

struct PlaybackProgressBarView: View {
    @ObservedObject var progress: PlaybackProgressModel
    let sleepTimer: SleepTimerModel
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
                SleepTimerBadgeView(sleepTimer: sleepTimer, isDarkText: true)
                Spacer()
                Text(TimeFormatter.string(fromMs: progress.durationMs))
                    .transaction { $0.animation = nil }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }
}
