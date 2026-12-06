import SwiftUI

struct MiniPlayerBar: View {
    @ObservedObject var player: AudioPlayerManager
    @ObservedObject var library: BookLibraryStore
    let onTapOpen: () -> Void

    var body: some View {
        if let book = player.currentBook, let chapter = player.currentChapter {
            VStack(spacing: 0) {
                MiniPlayerProgressLine(progress: player.progress)

                HStack(spacing: 12) {
                    BookCoverThumbnailView(
                        book: book,
                        library: library,
                        width: 38,
                        height: 50,
                        cornerRadius: 6,
                        placeholderIconSize: 16,
                        placeholderOpacity: 0.15
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            if let lyric = player.activeSentenceText?.trimmingCharacters(in: .whitespacesAndNewlines), !lyric.isEmpty {
                                Image(systemName: "waveform")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(BrandPalette.clownfishOrange)
                                Text(lyric)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                    .id(player.activeSentenceId ?? "lyric")
                                    .transition(.opacity)
                            } else {
                                Text(chapter.title)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                            }
                        }
                        .animation(.easeInOut(duration: 0.2), value: player.activeSentenceId)

                        MiniPlayerSubtitle(bookTitle: book.title, chapterTitle: chapter.title, progress: player.progress)
                    }

                    Spacer()

                    PlayPauseCircleButton(isPlaying: player.isPlaying, size: 38, iconFont: .title3) {
                        player.togglePlayPause()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .contentShape(Rectangle())
            .onTapGesture(perform: onTapOpen)
        }
    }
}

private struct MiniPlayerProgressLine: View {
    @ObservedObject var progress: PlaybackProgressModel

    var body: some View {
        let ratio = progress.durationMs > 0
            ? Double(progress.currentMs) / Double(progress.durationMs)
            : 0.0

        GeometryReader { geo in
            Rectangle()
                .fill(BrandPalette.clownfishOrange.opacity(0.18))
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(BrandPalette.clownfishOrange)
                        .frame(width: geo.size.width * min(1, max(0, ratio)))
                        .animation(.linear(duration: 0.2), value: ratio)
                }
        }
        .frame(height: 2.5)
    }
}

private struct MiniPlayerSubtitle: View {
    let bookTitle: String
    let chapterTitle: String
    @ObservedObject var progress: PlaybackProgressModel

    var body: some View {
        Text("\(bookTitle) · \(chapterTitle) · \(TimeFormatter.string(fromSeconds: progress.currentSecond)) / \(TimeFormatter.string(fromMs: progress.durationMs))")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .transaction { $0.animation = nil }
    }
}
