import SwiftUI
import UIKit

enum ShareCardStyle: String, CaseIterable, Identifiable {
    case warmPaper
    case oceanMist
    case inkNight

    struct Palette {
        let displayName: String
        let gradientColors: [Color]
        let primaryText: Color
        let secondaryText: Color
        let quoteAccent: Color
        let dividerColor: Color
        let borderColor: Color
    }

    var id: String { rawValue }

    var palette: Palette {
        switch self {
        case .warmPaper:
            return Palette(
                displayName: String(localized: "宣纸暖白"),
                gradientColors: [Color(red: 0.992, green: 0.980, blue: 0.955), Color(red: 0.968, green: 0.949, blue: 0.910)],
                primaryText: Color(red: 0.14, green: 0.13, blue: 0.12),
                secondaryText: Color(red: 0.45, green: 0.42, blue: 0.38),
                quoteAccent: BrandPalette.clownfishOrange.opacity(0.32),
                dividerColor: Color(red: 0.35, green: 0.28, blue: 0.20).opacity(0.11),
                borderColor: Color(red: 0.45, green: 0.36, blue: 0.25).opacity(0.12)
            )
        case .oceanMist:
            return Palette(
                displayName: String(localized: "雅致深海"),
                gradientColors: [Color(red: 0.945, green: 0.972, blue: 0.980), Color(red: 0.898, green: 0.945, blue: 0.962)],
                primaryText: Color(red: 0.07, green: 0.21, blue: 0.29),
                secondaryText: Color(red: 0.28, green: 0.43, blue: 0.50),
                quoteAccent: BrandPalette.oceanTeal.opacity(0.28),
                dividerColor: BrandPalette.oceanTeal.opacity(0.14),
                borderColor: BrandPalette.oceanTeal.opacity(0.16)
            )
        case .inkNight:
            return Palette(
                displayName: String(localized: "深夜墨韵"),
                gradientColors: [Color(red: 0.11, green: 0.125, blue: 0.145), Color(red: 0.075, green: 0.085, blue: 0.105)],
                primaryText: Color(red: 0.92, green: 0.92, blue: 0.94),
                secondaryText: Color(red: 0.62, green: 0.64, blue: 0.70),
                quoteAccent: BrandPalette.clownfishOrange.opacity(0.45),
                dividerColor: Color.white.opacity(0.12),
                borderColor: Color.white.opacity(0.10)
            )
        }
    }

    var displayName: String { palette.displayName }
    var backgroundGradient: LinearGradient {
        LinearGradient(colors: palette.gradientColors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    var primaryText: Color { palette.primaryText }
    var secondaryText: Color { palette.secondaryText }
    var quoteAccent: Color { palette.quoteAccent }
    var dividerColor: Color { palette.dividerColor }
    var borderColor: Color { palette.borderColor }
}

/// 预览与导出共用的书摘卡片排版。
struct HighlightShareCardView: View {
    static let width: CGFloat = 390

    let highlight: BookHighlight
    let coverImage: UIImage?
    let style: ShareCardStyle
    let showCover: Bool
    let showNote: Bool

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy.MM.dd"
        return df
    }()

    private var quoteFontSize: CGFloat {
        let len = highlight.quoteText.count
        if len <= 60 { return 22 }
        if len <= 140 { return 19 }
        return 17
    }

    private var quoteFont: Font {
        if UIFont(name: "Songti SC", size: quoteFontSize) != nil {
            return .custom("Songti SC", size: quoteFontSize)
        }
        return .system(size: quoteFontSize, weight: .regular, design: .serif)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 顶部：装饰引号 + 可选书籍微缩封面
            HStack(alignment: .top) {
                Text("“")
                    .font(.system(size: 62, weight: .bold, design: .serif))
                    .foregroundStyle(style.quoteAccent)
                    .frame(height: 44, alignment: .topLeading)

                Spacer()

                if showCover, let coverImage {
                    Image(uiImage: coverImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 38, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(style.borderColor, lineWidth: 0.6)
                        )
                        .shadow(color: .black.opacity(0.10), radius: 4, y: 2)
                }
            }
            .padding(.bottom, 16)

            // 中部：宽行距金句正文
            Text(highlight.quoteText)
                .font(quoteFont)
                .foregroundStyle(style.primaryText)
                .lineSpacing(11)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            // 可选想法批注
            if showNote, let note = highlight.note, !note.isEmpty {
                HStack(alignment: .top, spacing: 10) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(highlight.color.swatchColor.opacity(0.75))
                        .frame(width: 3)

                    Text(note)
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundStyle(style.secondaryText)
                        .lineSpacing(5)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 22)
            }

            Spacer(minLength: 34)

            // 出处落款
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(BrandPalette.clownfishOrange.opacity(0.85))
                    .frame(width: 24, height: 2.5)
                    .padding(.bottom, 4)

                Text("《\(highlight.bookTitle)》")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(style.primaryText)
                    .lineLimit(2)

                Text("\(highlight.bookAuthor) · \(highlight.chapterTitle)")
                    .font(.system(size: 12))
                    .foregroundStyle(style.secondaryText)
                    .lineLimit(2)
            }
            .padding(.bottom, 22)

            Rectangle()
                .fill(style.dividerColor)
                .frame(height: 0.8)
                .padding(.bottom, 18)

            // 底部品牌栏：Logo + 「鱼听」中文名 + 副标 + 日期
            HStack(alignment: .center, spacing: 12) {
                Image("BrandLogo")
                    .resizable()
                    .scaledToFill()
                    .frame(width: 38, height: 38)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(style.borderColor, lineWidth: 0.6)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text("鱼听")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(style.primaryText)

                    Text("边看边听 · 静享好书")
                        .font(.system(size: 11))
                        .foregroundStyle(style.secondaryText)
                }

                Spacer()

                Text(Self.dateFormatter.string(from: highlight.createdAt))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(style.secondaryText.opacity(0.85))
            }
        }
        .padding(.horizontal, 36)
        .padding(.top, 42)
        .padding(.bottom, 34)
        .frame(width: Self.width)
        .frame(minHeight: 520, alignment: .topLeading)
        .background(style.backgroundGradient)
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(style.borderColor, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

private struct ShareActivityPayload: Identifiable {
    let id = UUID()
    let image: UIImage
}

struct HighlightShareSheet: View {
    let highlight: BookHighlight
    let coverImage: UIImage?

    @Environment(\.dismiss) private var dismiss
    @State private var selectedStyle: ShareCardStyle = .warmPaper
    @State private var showCover = true
    @State private var showNote = true
    @State private var shareActivityPayload: ShareActivityPayload?
    @State private var saveAlertMessage: String?

    var body: some View {
        AppNavigationView {
            VStack(spacing: 0) {
                ScrollView {
                    let previewScale = min(1.0, max(0.72, (UIScreen.main.bounds.width - 36) / HighlightShareCardView.width))
                    VStack(spacing: 20) {
                        cardView
                            .scaleEffect(previewScale)
                            .shadow(color: .black.opacity(0.14), radius: 18, y: 8)
                            .padding(.horizontal, 16)
                            .padding(.top, 16)
                            .padding(.bottom, 8)
                    }
                    .frame(maxWidth: .infinity)
                }
                .background(Color(uiColor: .systemGroupedBackground))

                controlPanel
            }
            .navigationTitle("分享书摘卡片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(item: $shareActivityPayload) { payload in
                ActivityShareSheet(items: [payload.image])
            }
            .alert("保存结果", isPresented: Binding(
                get: { saveAlertMessage != nil },
                set: { if !$0 { saveAlertMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(saveAlertMessage ?? "")
            }
        }
    }

    private var cardView: some View {
        HighlightShareCardView(
            highlight: highlight,
            coverImage: coverImage,
            style: selectedStyle,
            showCover: showCover,
            showNote: showNote
        )
    }

    private var controlPanel: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                ForEach(ShareCardStyle.allCases) { style in
                    let isSelected = selectedStyle == style
                    Button {
                        selectedStyle = style
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(style.backgroundGradient)
                                .frame(width: 16, height: 16)
                                .overlay(
                                    Circle().stroke(style.borderColor, lineWidth: 1)
                                )
                            Text(style.displayName)
                                .font(.caption.weight(isSelected ? .semibold : .regular))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity)
                        .background(
                            isSelected ? BrandPalette.clownfishOrange.opacity(0.14) : Color.secondary.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 10)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(isSelected ? BrandPalette.clownfishOrange : .clear, lineWidth: 1.5)
                        )
                        .foregroundStyle(isSelected ? BrandPalette.clownfishOrange : .primary)
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 16) {
                if coverImage != nil {
                    Toggle("显示封面", isOn: $showCover)
                        .font(.caption)
                        .tint(BrandPalette.clownfishOrange)
                }
                if let note = highlight.note, !note.isEmpty {
                    Toggle("显示想法", isOn: $showNote)
                        .font(.caption)
                        .tint(BrandPalette.clownfishOrange)
                }
            }

            HStack(spacing: 12) {
                Button {
                    saveToPhotoAlbum()
                } label: {
                    Label("保存图片", systemImage: "square.and.arrow.down")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)

                Button {
                    if let img = renderShareImage() {
                        shareActivityPayload = ShareActivityPayload(image: img)
                    } else {
                        saveAlertMessage = String(localized: "图片渲染失败，请尝试精简正文后重试。")
                    }
                } label: {
                    Label("分享给好友", systemImage: "square.and.arrow.up")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(BrandPalette.clownfishOrange, in: RoundedRectangle(cornerRadius: 12))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 16)
        .background(.regularMaterial)
        .overlay(alignment: .top) {
            Divider()
        }
    }

    @MainActor
    private func renderShareImage() -> UIImage? {
        // 估算内容高度；长书摘降档 2x 导出防止突破 Metal 最大纹理高度上限返回 nil
        let estimatedLines = max(4, highlight.quoteText.count / 14 + (showNote ? (highlight.note?.count ?? 0) / 18 : 0))
        let safeScale: CGFloat = estimatedLines > 45 ? 2.0 : 3.0

        if #available(iOS 16.0, *) {
            let renderer = ImageRenderer(content: cardView)
            renderer.scale = safeScale
            renderer.isOpaque = false
            return renderer.uiImage
        }

        let host = UIHostingController(rootView: cardView)
        let view = host.view!
        let size = view.systemLayoutSizeFitting(
            CGSize(width: HighlightShareCardView.width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        guard size.width > 0, size.height > 0 else { return nil }
        view.frame = CGRect(origin: .zero, size: size)
        view.backgroundColor = .clear
        view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = size.height * 3.0 > 6000 ? 2.0 : safeScale
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            view.layer.render(in: context.cgContext)
        }
    }

    @MainActor
    private func saveToPhotoAlbum() {
        guard let image = renderShareImage() else {
            saveAlertMessage = String(localized: "图片渲染失败，请重试。")
            return
        }
        PhotoAlbumSaveOperation.save(image) { error in
            if let error {
                saveAlertMessage = String(localized: "保存失败：\(error.localizedDescription)\n请在系统设置中允许「鱼听」访问相册。")
            } else {
                saveAlertMessage = String(localized: "书摘卡片已保存到相册。")
            }
        }
    }
}

/// 独立持有的单次相册保存回调桥接器（替代全局可变单例，杜绝并发保存回调互相覆盖）。
private final class PhotoAlbumSaveOperation: NSObject {
    private var completion: (@MainActor (Error?) -> Void)?
    private var selfRetain: PhotoAlbumSaveOperation?

    @MainActor
    static func save(_ image: UIImage, completion: @escaping @MainActor (Error?) -> Void) {
        let op = PhotoAlbumSaveOperation()
        op.completion = completion
        op.selfRetain = op
        UIImageWriteToSavedPhotosAlbum(
            image,
            op,
            #selector(didFinishSaving(_:didFinishSavingWithError:contextInfo:)),
            nil
        )
    }

    @objc private func didFinishSaving(
        _ image: UIImage,
        didFinishSavingWithError error: Error?,
        contextInfo: UnsafeRawPointer
    ) {
        let cb = completion
        completion = nil
        selfRetain = nil
        Task { @MainActor in
            cb?(error)
        }
    }
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
