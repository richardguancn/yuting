import SwiftUI
import UIKit

/// 复刻 JinZi 风格的四线三格与田字格组件，供认字大字卡与生字本共用。
struct PinyinSiXianGeView: View {
    let pinyin: String
    var fontSize: CGFloat = 34
    var height: CGFloat = 68
    var gridColor: Color = Color(red: 0.85, green: 0.42, blue: 0.36)

    var body: some View {
        ZStack {
            Canvas { ctx, size in
                let ys: [CGFloat] = [
                    size.height * 0.14,
                    size.height * 0.38,
                    size.height * 0.72,
                    size.height * 0.92
                ]
                let middleRect = CGRect(
                    x: 0,
                    y: ys[1],
                    width: size.width,
                    height: ys[2] - ys[1]
                )
                ctx.fill(Path(middleRect), with: .color(gridColor.opacity(0.06)))

                for (idx, y) in ys.enumerated() {
                    var path = Path()
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                    let isOuter = (idx == 0 || idx == 3)
                    let style = StrokeStyle(
                        lineWidth: isOuter ? 1.2 : 0.9,
                        dash: isOuter ? [] : [4, 4]
                    )
                    ctx.stroke(
                        path,
                        with: .color(gridColor.opacity(isOuter ? 0.65 : 0.42)),
                        style: style
                    )
                }
            }

            Text(pinyin)
                .font(PinyinFont.swiftUIFont(size: fontSize))
                .foregroundStyle(Color.primary)
                .minimumScaleFactor(0.65)
                .lineLimit(1)
                .offset(y: -height * 0.04)
        }
        .frame(height: height)
    }
}

struct TianZiGeCharView: View {
    let character: String
    var boxSize: CGFloat = 136
    var fontSize: CGFloat = 84
    var gridColor: Color = Color(red: 0.85, green: 0.42, blue: 0.36)

    private var kaitiFont: Font {
        if UIFont(name: "STKaiti", size: fontSize) != nil {
            return Font.custom("STKaiti", size: fontSize)
        }
        if UIFont(name: "Kaiti SC", size: fontSize) != nil {
            return Font.custom("Kaiti SC", size: fontSize)
        }
        return Font.system(size: fontSize, weight: .medium)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))

            Canvas { ctx, size in
                let rect = CGRect(origin: .zero, size: size)
                var cross = Path()
                cross.move(to: CGPoint(x: size.width / 2, y: 0))
                cross.addLine(to: CGPoint(x: size.width / 2, y: size.height))
                cross.move(to: CGPoint(x: 0, y: size.height / 2))
                cross.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                ctx.stroke(
                    cross,
                    with: .color(gridColor.opacity(0.40)),
                    style: StrokeStyle(lineWidth: 0.9, dash: [4, 4])
                )

                var diag = Path()
                diag.move(to: .zero)
                diag.addLine(to: CGPoint(x: size.width, y: size.height))
                diag.move(to: CGPoint(x: size.width, y: 0))
                diag.addLine(to: CGPoint(x: 0, y: size.height))
                ctx.stroke(
                    diag,
                    with: .color(gridColor.opacity(0.18)),
                    style: StrokeStyle(lineWidth: 0.7, dash: [3, 5])
                )

                ctx.stroke(
                    Path(roundedRect: rect.insetBy(dx: 1, dy: 1), cornerRadius: 12),
                    with: .color(gridColor.opacity(0.75)),
                    style: StrokeStyle(lineWidth: 1.6)
                )
            }

            Text(character)
                .font(kaitiFont)
                .foregroundStyle(.primary)
        }
        .frame(width: boxSize, height: boxSize)
    }
}

struct CharacterDetailSheet: View {
    let payload: CharacterTapPayload
    @ObservedObject var vocabulary: VocabularyStore
    let onPlayFromSentence: (SentenceItem) -> Void

    @ObservedObject private var speech = CharacterSpeechService.shared
    @Environment(\.dismiss) private var dismiss

    private var isSaved: Bool {
        vocabulary.contains(character: payload.character, pinyin: payload.pinyin)
    }

    private var isPolyphonic: Bool {
        payload.allPinyins.count > 1
    }

    private var highlightedSentence: AttributedString {
        let text = payload.sentence.displayText
        var attributed = AttributedString(text)
        var searchStart = attributed.startIndex
        while searchStart < attributed.endIndex,
              let range = attributed[searchStart..<attributed.endIndex].range(of: payload.character) {
            attributed[range].foregroundColor = BrandPalette.clownfishOrange
            attributed[range].font = .body.weight(.bold)
            searchStart = range.upperBound
        }
        return attributed
    }

    var body: some View {
        AppNavigationView {
            ScrollView {
                VStack(spacing: 18) {
                    // 四线三格 + 田字格主字卡
                    VStack(spacing: 12) {
                        PinyinSiXianGeView(
                            pinyin: payload.pinyin.isEmpty ? "—" : payload.pinyin,
                            fontSize: 34,
                            height: 68
                        )
                        .frame(maxWidth: 240)

                        TianZiGeCharView(character: payload.character, boxSize: 138, fontSize: 86)
                    }
                    .padding(.vertical, 18)
                    .padding(.horizontal, 20)
                    .frame(maxWidth: .infinity)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))

                    // 多音字提示
                    if isPolyphonic {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 6) {
                                Image(systemName: "sparkles")
                                    .foregroundStyle(BrandPalette.clownfishOrange)
                                Text("多音字小提示")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text("本句读 \(payload.pinyin)")
                                    .font(PinyinFont.swiftUIFont(size: 15))
                                    .foregroundStyle(BrandPalette.clownfishOrange)
                            }

                            FlowLayoutHStack(items: payload.allPinyins) { py in
                                let isCurrent = py == payload.pinyin
                                Button {
                                    speech.speak(payload.character, rate: 0.34)
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(py)
                                            .font(PinyinFont.swiftUIFont(size: 17))
                                        if isCurrent {
                                            Text("本句")
                                                .font(.caption2.weight(.semibold))
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(
                                        isCurrent ? BrandPalette.clownfishOrange : Color.secondary.opacity(0.12),
                                        in: Capsule()
                                    )
                                    .foregroundStyle(isCurrent ? .white : .primary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                    }

                    // 来源例句
                    VStack(alignment: .leading, spacing: 8) {
                        Text("书里的句子")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(highlightedSentence)
                            .font(.body)
                            .lineSpacing(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))

                    // 大号儿童友好操作按钮
                    VStack(spacing: 12) {
                        Button {
                            speech.speak(payload.character, rate: 0.34)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: speech.isSpeaking ? "waveform" : "speaker.wave.2.fill")
                                    .font(.title3)
                                Text("读一读这个字")
                                    .font(.headline)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .background(BrandPalette.clownfishOrange, in: RoundedRectangle(cornerRadius: 16))
                            .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)

                        HStack(spacing: 12) {
                            Button {
                                vocabulary.toggleSave(
                                    character: payload.character,
                                    pinyin: payload.pinyin,
                                    allPinyins: payload.allPinyins,
                                    contextSentence: payload.sentence.displayText,
                                    bookId: payload.bookId,
                                    bookTitle: payload.bookTitle,
                                    chapterId: payload.chapterId,
                                    audioStartMs: payload.sentence.startMs
                                )
                            } label: {
                                Label(
                                    isSaved ? "已加入生字本" : "加入生字本",
                                    systemImage: isSaved ? "star.fill" : "star"
                                )
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(
                                    isSaved ? BrandPalette.oceanTeal.opacity(0.14) : Color(uiColor: .secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 14)
                                )
                                .foregroundStyle(isSaved ? BrandPalette.oceanTeal : .primary)
                            }
                            .buttonStyle(.plain)

                            Button {
                                let targetSentence = payload.sentence
                                dismiss()
                                onPlayFromSentence(targetSentence)
                            } label: {
                                Label("听这句", systemImage: "play.circle.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 13)
                                    .background(BrandPalette.oceanTeal, in: RoundedRectangle(cornerRadius: 14))
                                    .foregroundStyle(.white)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(16)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("认字卡片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .onDisappear {
                speech.stop()
            }
        }
        .appSheetHeight(allowsLarge: true)
    }
}

private struct FlowLayoutHStack<Data: RandomAccessCollection, Content: View>: View where Data.Element: Hashable {
    let items: Data
    @ViewBuilder let content: (Data.Element) -> Content

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(items), id: \.self) { item in
                    content(item)
                }
            }
        }
    }
}
