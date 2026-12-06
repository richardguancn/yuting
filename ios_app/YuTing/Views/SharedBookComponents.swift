import SwiftUI
import UIKit

/// 异步缩略图封面组件：先尝试命中内存缓存，未命中时在后台按目标像素解码，避免主线程卡顿与多处重复代码。
struct BookCoverThumbnailView: View {
    let book: BookManifest
    let library: BookLibraryStore
    var width: CGFloat = 50
    var height: CGFloat = 68
    var cornerRadius: CGFloat = 7
    var placeholderIconSize: CGFloat = 20
    var placeholderOpacity: Double = 0.14
    var showShadow: Bool = false

    @State private var loadedImage: UIImage?

    private var displayedImage: UIImage? {
        loadedImage ?? library.cachedCoverImage(for: book)
    }

    var body: some View {
        let targetMaxPixel = max(120, Int(max(width, height) * 2.5))
        let taskKey = "\(book.bookId)|\(book.coverImage ?? "")|\(targetMaxPixel)"

        Group {
            if let image = displayedImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            } else {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(BrandPalette.oceanTeal.opacity(placeholderOpacity))
                    .frame(width: width, height: height)
                    .overlay {
                        Image(systemName: "book.closed.fill")
                            .font(.system(size: placeholderIconSize))
                            .foregroundStyle(BrandPalette.oceanTeal)
                    }
            }
        }
        .shadow(color: showShadow ? .black.opacity(0.18) : .clear, radius: showShadow ? 8 : 0, y: showShadow ? 4 : 0)
        .task(id: taskKey) {
            if let cached = library.cachedCoverImage(for: book) {
                loadedImage = cached
                return
            }
            let thumb = await library.loadCoverThumbnailAsync(for: book, maxPixelSize: targetMaxPixel)
            if !Task.isCancelled {
                loadedImage = thumb
            }
        }
    }
}

/// 统一空状态占位视图。
struct EmptyStatePlaceholder<Footer: View>: View {
    let systemImage: String
    var iconSize: CGFloat = 48
    var iconColor: Color = BrandPalette.clownfishOrange.opacity(0.85)
    let title: String
    var subtitle: String? = nil
    var titleFont: Font = .headline
    var horizontalPadding: CGFloat = 36
    @ViewBuilder var footer: () -> Footer

    init(
        systemImage: String,
        iconSize: CGFloat = 48,
        iconColor: Color = BrandPalette.clownfishOrange.opacity(0.85),
        title: String,
        subtitle: String? = nil,
        titleFont: Font = .headline,
        horizontalPadding: CGFloat = 36,
        @ViewBuilder footer: @escaping () -> Footer = { EmptyView() }
    ) {
        self.systemImage = systemImage
        self.iconSize = iconSize
        self.iconColor = iconColor
        self.title = title
        self.subtitle = subtitle
        self.titleFont = titleFont
        self.horizontalPadding = horizontalPadding
        self.footer = footer
    }

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize))
                .foregroundStyle(iconColor)

            Text(title)
                .font(titleFont)
                .multilineTextAlignment(.center)

            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, horizontalPadding)
            }

            footer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 主线程安全的高亮时间格式化器。
@MainActor
enum HighlightDateFormat {
    private static let formatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale.current
        df.setLocalizedDateFormatFromTemplate("MMddHHmm")
        return df
    }()

    static func string(from date: Date) -> String {
        formatter.string(from: date)
    }
}

/// 统一划线列表行，复用于全局划线列表与本书抽屉划线标签页。
struct HighlightItemRow<TrailingActions: View>: View {
    let item: BookHighlight
    let subtitle: String
    var timestampText: String? = nil
    var noteBackground: Bool = true
    @ViewBuilder var trailingActions: () -> TrailingActions

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(item.color.swatchColor)
                    .frame(width: 3.5)

                VStack(alignment: .leading, spacing: 6) {
                    Text(item.quoteText)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineSpacing(4)

                    if let note = item.note, !note.isEmpty {
                        Text("想法：\(note)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, noteBackground ? 8 : 0)
                            .padding(.vertical, noteBackground ? 5 : 0)
                            .background(
                                noteBackground ? Color(uiColor: .tertiarySystemGroupedBackground) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                    }

                    HStack(spacing: 6) {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        if let timestampText {
                            Text(timestampText)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }

            trailingActions()
        }
        .padding(.vertical, 4)
    }
}

/// 统一圆形播放/暂停主按钮。
struct PlayPauseCircleButton: View {
    let isPlaying: Bool
    var size: CGFloat = 54
    var iconFont: Font = .title2
    var accessibilityHintText: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .font(iconFont)
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(BrandPalette.clownfishOrange, in: Circle())
                .shadow(color: BrandPalette.clownfishOrange.opacity(0.28), radius: 6, y: 3)
                .animation(.easeInOut(duration: 0.16), value: isPlaying)
        }
        .buttonStyle(PressScaleButtonStyle(scale: 0.9))
        .accessibilityLabel(isPlaying ? String(localized: "暂停") : String(localized: "播放"))
        .accessibilityHint(accessibilityHintText ?? "")
    }
}

/// 统一“回到正在听”悬浮按钮。
struct PlaybackFollowBanner: View {
    var title: String = String(localized: "回到正在听")
    var foregroundColor: Color = .white
    var backgroundColor: Color = BrandPalette.clownfishOrange
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: "dot.radiowaves.left.and.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(foregroundColor)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(backgroundColor, in: Capsule())
                .shadow(color: .black.opacity(0.18), radius: 8, y: 4)
        }
        .buttonStyle(.plain)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// 睡眠定时倒计时独立观察视图：仅本视图随每秒倒计时刷新，不牵连阅读器主体重绘。
struct SleepTimerBadgeView: View {
    @ObservedObject var sleepTimer: SleepTimerModel
    var isDarkText: Bool = false

    var body: some View {
        if let rem = sleepTimer.remainingSeconds {
            Label(TimeFormatter.string(fromSeconds: rem), systemImage: "moon.zzz.fill")
                .font(.caption.monospacedDigit())
                .foregroundStyle(isDarkText ? BrandPalette.clownfishOrange : BrandPalette.oceanTeal)
        }
    }
}

/// 仅当开启睡眠定时且未显示播放底栏时才占高度的底部条，防止出现空毛玻璃条。
struct SleepTimerBottomStripView: View {
    @ObservedObject var sleepTimer: SleepTimerModel

    var body: some View {
        if let rem = sleepTimer.remainingSeconds {
            Label(TimeFormatter.string(fromSeconds: rem), systemImage: "moon.zzz.fill")
                .font(.caption.monospacedDigit())
                .foregroundStyle(BrandPalette.clownfishOrange)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(.regularMaterial)
        }
    }
}
