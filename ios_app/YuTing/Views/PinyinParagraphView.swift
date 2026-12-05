import SwiftUI
import UIKit

struct CharacterTapPayload: Identifiable, Equatable {
    let id = UUID()
    let character: String
    let pinyin: String
    let allPinyins: [String]
    let sentence: SentenceItem
    let bookId: String
    let bookTitle: String
    let chapterId: String
}

/// 支持「上拼音、下汉字」双行排版的段落视图，复刻 JinZi 字体与清晰度标准，兼顾标点避头尾、句级高亮及逐字跟读游标。
struct PinyinParagraphView: View, Equatable {
    let bookId: String
    let bookTitle: String
    let chapterId: String
    let paragraph: ParagraphItem
    let activeSentenceId: String?
    let activeSpokenCharIndex: Int?
    let fontSize: Double
    let lineSpacing: Double
    let showPinyin: Bool
    let isChildMode: Bool
    let theme: ReaderTheme
    let onTapSentence: (SentenceItem) -> Void
    let onTapCharacter: (CharacterTapPayload) -> Void

    static nonisolated func == (lhs: PinyinParagraphView, rhs: PinyinParagraphView) -> Bool {
        let lhsContains = lhs.activeSentenceId.map { id in lhs.paragraph.sentences.contains(where: { $0.id == id }) } ?? false
        let rhsContains = rhs.activeSentenceId.map { id in rhs.paragraph.sentences.contains(where: { $0.id == id }) } ?? false
        return lhs.bookId == rhs.bookId
            && lhs.chapterId == rhs.chapterId
            && lhs.paragraph == rhs.paragraph
            && lhsContains == rhsContains
            && (!lhsContains || lhs.activeSentenceId == rhs.activeSentenceId)
            && (!lhsContains || lhs.activeSpokenCharIndex == rhs.activeSpokenCharIndex)
            && lhs.fontSize == rhs.fontSize
            && lhs.lineSpacing == rhs.lineSpacing
            && lhs.showPinyin == rhs.showPinyin
            && lhs.isChildMode == rhs.isChildMode
            && lhs.theme == rhs.theme
    }

    var body: some View {
        Group {
            if paragraph.kind == .quote {
                HStack(alignment: .top, spacing: 12) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(BrandPalette.clownfishOrange.opacity(0.75))
                        .frame(width: 3.5)
                    representableBody
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 12)
                .background(theme.surfaceColor.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
                .padding(.bottom, isChildMode ? 18 : 14)
            } else {
                representableBody
                    .padding(.top, paragraph.kind == .subheading ? 16 : 0)
                    .padding(.bottom, paragraph.kind == .heading ? 20 : (isChildMode ? 18 : 14))
            }
        }
    }

    private var representableBody: some View {
        PinyinParagraphRepresentable(
            bookId: bookId,
            bookTitle: bookTitle,
            chapterId: chapterId,
            paragraphKind: paragraph.kind,
            sentences: paragraph.sentences,
            activeSentenceId: activeSentenceId,
            activeSpokenCharIndex: activeSpokenCharIndex,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            showPinyin: showPinyin,
            isChildMode: isChildMode,
            theme: theme,
            textColorOverride: nil,
            highlightActiveSentenceBox: true,
            onTapSentence: onTapSentence,
            onTapCharacter: onTapCharacter
        )
    }
}

/// 供听读（歌词）页与标题复用的轻量单句/双行注音视图。
struct PinyinSentenceView: View {
    let bookId: String
    let bookTitle: String
    let chapterId: String
    let sentence: SentenceItem
    let isActive: Bool
    let activeSpokenCharIndex: Int?
    let fontSize: Double
    let lineSpacing: Double
    let showPinyin: Bool
    let isChildMode: Bool
    let theme: ReaderTheme
    let textColorOverride: UIColor?
    let onTapSentence: (SentenceItem) -> Void
    let onTapCharacter: (CharacterTapPayload) -> Void

    var body: some View {
        PinyinParagraphRepresentable(
            bookId: bookId,
            bookTitle: bookTitle,
            chapterId: chapterId,
            paragraphKind: .body,
            sentences: [sentence],
            activeSentenceId: isActive ? sentence.id : nil,
            activeSpokenCharIndex: isActive ? activeSpokenCharIndex : nil,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            showPinyin: showPinyin,
            isChildMode: isChildMode,
            theme: theme,
            textColorOverride: textColorOverride,
            highlightActiveSentenceBox: false,
            onTapSentence: onTapSentence,
            onTapCharacter: onTapCharacter
        )
    }
}

private struct PinyinParagraphRepresentable: UIViewRepresentable {
    let bookId: String
    let bookTitle: String
    let chapterId: String
    let paragraphKind: ParagraphKind
    let sentences: [SentenceItem]
    let activeSentenceId: String?
    let activeSpokenCharIndex: Int?
    let fontSize: Double
    let lineSpacing: Double
    let showPinyin: Bool
    let isChildMode: Bool
    let theme: ReaderTheme
    let textColorOverride: UIColor?
    let highlightActiveSentenceBox: Bool
    let onTapSentence: (SentenceItem) -> Void
    let onTapCharacter: (CharacterTapPayload) -> Void

    func makeUIView(context: Context) -> PinyinParagraphUIView {
        let view = PinyinParagraphUIView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.contentMode = .redraw
        return view
    }

    func updateUIView(_ uiView: PinyinParagraphUIView, context: Context) {
        uiView.configure(
            bookId: bookId,
            bookTitle: bookTitle,
            chapterId: chapterId,
            paragraphKind: paragraphKind,
            sentences: sentences,
            activeSentenceId: activeSentenceId,
            activeSpokenCharIndex: activeSpokenCharIndex,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            showPinyin: showPinyin,
            isChildMode: isChildMode,
            theme: theme,
            textColorOverride: textColorOverride,
            highlightActiveSentenceBox: highlightActiveSentenceBox,
            onTapSentence: onTapSentence,
            onTapCharacter: onTapCharacter
        )
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PinyinParagraphUIView, context: Context) -> CGSize? {
        let targetWidth = proposal.width ?? (UIScreen.main.bounds.width - 36)
        return uiView.measureSize(forWidth: targetWidth)
    }
}

private final class PinyinParagraphUIView: UIView, UIGestureRecognizerDelegate {
    private struct SourceCell {
        let origin: String
        let pinyin: String
        let isChinese: Bool
        let isPunctuation: Bool
        let isWhitespace: Bool
        let isNoLineStart: Bool
        let isNoLineEnd: Bool
        let sentence: SentenceItem
        let sentenceCharStart: Int
        let sentenceCharEnd: Int
    }

    private struct LaidOutCell {
        let source: SourceCell
        let lineIndex: Int
        let cellRect: CGRect
        let pinyinRect: CGRect
        let hanziRect: CGRect
        let pinyinFont: UIFont
    }

    private var bookId: String = ""
    private var bookTitle: String = ""
    private var chapterId: String = ""
    private var paragraphKind: ParagraphKind = .body
    private var sentences: [SentenceItem] = []
    private var activeSentenceId: String?
    private var activeSpokenCharIndex: Int?
    private var fontSize: Double = 24
    private var lineSpacing: Double = 12
    private var showPinyin: Bool = true
    private var isChildMode: Bool = false
    private var theme: ReaderTheme = .paper
    private var textColorOverride: UIColor?
    private var highlightActiveSentenceBox: Bool = true

    private var onTapSentence: ((SentenceItem) -> Void)?
    private var onTapCharacter: ((CharacterTapPayload) -> Void)?

    private var sourceCells: [SourceCell] = []
    private var laidOutCells: [LaidOutCell] = []
    private var layoutWidth: CGFloat = 0
    private var layoutHeight: CGFloat = 0
    private var hanziFont: UIFont = UIFont.systemFont(ofSize: 24)
    private var basePinyinFont: UIFont = PinyinFont.uiFont(size: 12)

    private var currentSentenceSignature: String = ""
    private let horizontalInset: CGFloat = 4
    private let verticalInset: CGFloat = 4

    private static let noLineStartChars: Set<String> = [
        "，", "。", "！", "？", "、", "；", "：", "》", "”", "’", "）", "】", "…", "—",
        ",", ".", "!", "?", ";", ":", ")", "]", "}"
    ]
    private static let noLineEndChars: Set<String> = [
        "《", "“", "‘", "（", "【", "(", "[", "{"
    ]
    private static let punctuationSet: Set<String> = noLineStartChars.union(noLineEndChars).union(["·", "-", "–"])

    override init(frame: CGRect) {
        super.init(frame: frame)
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        addGestureRecognizer(tap)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        longPress.delegate = self
        addGestureRecognizer(longPress)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        bookId: String,
        bookTitle: String,
        chapterId: String,
        paragraphKind: ParagraphKind,
        sentences: [SentenceItem],
        activeSentenceId: String?,
        activeSpokenCharIndex: Int?,
        fontSize: Double,
        lineSpacing: Double,
        showPinyin: Bool,
        isChildMode: Bool,
        theme: ReaderTheme,
        textColorOverride: UIColor?,
        highlightActiveSentenceBox: Bool,
        onTapSentence: @escaping (SentenceItem) -> Void,
        onTapCharacter: @escaping (CharacterTapPayload) -> Void
    ) {
        self.bookId = bookId
        self.bookTitle = bookTitle
        self.chapterId = chapterId
        self.onTapSentence = onTapSentence
        self.onTapCharacter = onTapCharacter
        self.highlightActiveSentenceBox = highlightActiveSentenceBox

        let sig = sentences.map { "\($0.id):\($0.displayText):\($0.spokenText)" }.joined(separator: "|")
        let contentChanged = currentSentenceSignature != sig
            || self.paragraphKind != paragraphKind
            || self.fontSize != fontSize
            || self.lineSpacing != lineSpacing
            || self.showPinyin != showPinyin
            || self.isChildMode != isChildMode

        let visualChanged = contentChanged
            || self.activeSentenceId != activeSentenceId
            || self.activeSpokenCharIndex != activeSpokenCharIndex
            || self.theme != theme
            || self.textColorOverride != textColorOverride

        self.paragraphKind = paragraphKind
        self.sentences = sentences
        self.activeSentenceId = activeSentenceId
        self.activeSpokenCharIndex = activeSpokenCharIndex
        self.fontSize = fontSize
        self.lineSpacing = lineSpacing
        self.showPinyin = showPinyin
        self.isChildMode = isChildMode
        self.theme = theme
        self.textColorOverride = textColorOverride

        if contentChanged {
            currentSentenceSignature = sig
            rebuildSourceCells()
            layoutWidth = 0
            invalidateIntrinsicContentSize()
        }

        if visualChanged {
            setNeedsDisplay()
        }
    }

    private func resolvedHanziFont() -> UIFont {
        let baseSize = CGFloat(fontSize)
        switch paragraphKind {
        case .heading:
            let s = baseSize + 5
            return UIFont(name: "PingFangSC-Semibold", size: s) ?? UIFont.systemFont(ofSize: s, weight: .bold)
        case .subheading:
            let s = baseSize + 2
            return UIFont(name: "PingFangSC-Semibold", size: s) ?? UIFont.systemFont(ofSize: s, weight: .semibold)
        case .quote:
            let s = max(14, baseSize - 1)
            return UIFont(name: "PingFangSC-Regular", size: s) ?? UIFont.systemFont(ofSize: s, weight: .regular)
        case .body:
            if isChildMode {
                return UIFont(name: "PingFangSC-Medium", size: baseSize) ?? UIFont.systemFont(ofSize: baseSize, weight: .medium)
            }
            return UIFont(name: "PingFangSC-Regular", size: baseSize) ?? UIFont.systemFont(ofSize: baseSize, weight: .regular)
        }
    }

    private func rebuildSourceCells() {
        hanziFont = resolvedHanziFont()
        let pySize = max(11.0, round(hanziFont.pointSize * 0.44))
        basePinyinFont = PinyinFont.uiFont(size: pySize)

        var cells: [SourceCell] = []
        for (sIdx, sentence) in sentences.enumerated() {
            let tokens = PinyinService.shared.annotate(sentence: sentence)
            var idx = 0
            var charCursor = 0

            while idx < tokens.count {
                let tk = tokens[idx]
                let chStr = tk.origin
                let isASCIIWord = !tk.isChinese && Self.isAsciiWordChar(chStr)

                if isASCIIWord {
                    var word = chStr
                    let startOffset = charCursor
                    charCursor += chStr.count
                    var next = idx + 1
                    while next < tokens.count && !tokens[next].isChinese && Self.isAsciiWordChar(tokens[next].origin) {
                        word += tokens[next].origin
                        charCursor += tokens[next].origin.count
                        next += 1
                    }
                    cells.append(SourceCell(
                        origin: word,
                        pinyin: "",
                        isChinese: false,
                        isPunctuation: false,
                        isWhitespace: false,
                        isNoLineStart: false,
                        isNoLineEnd: false,
                        sentence: sentence,
                        sentenceCharStart: startOffset,
                        sentenceCharEnd: charCursor
                    ))
                    idx = next
                    continue
                }

                let startOffset = charCursor
                charCursor += chStr.count
                let isWhite = chStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let isPunct = !tk.isChinese && Self.punctuationSet.contains(chStr)
                cells.append(SourceCell(
                    origin: chStr,
                    pinyin: tk.pinyin,
                    isChinese: tk.isChinese,
                    isPunctuation: isPunct,
                    isWhitespace: isWhite,
                    isNoLineStart: Self.noLineStartChars.contains(chStr),
                    isNoLineEnd: Self.noLineEndChars.contains(chStr),
                    sentence: sentence,
                    sentenceCharStart: startOffset,
                    sentenceCharEnd: charCursor
                ))
                idx += 1
            }

            if sIdx + 1 < sentences.count {
                cells.append(SourceCell(
                    origin: " ",
                    pinyin: "",
                    isChinese: false,
                    isPunctuation: false,
                    isWhitespace: true,
                    isNoLineStart: false,
                    isNoLineEnd: false,
                    sentence: sentence,
                    sentenceCharStart: max(0, charCursor - 1),
                    sentenceCharEnd: charCursor
                ))
            }
        }
        self.sourceCells = cells
    }

    private static func isAsciiWordChar(_ s: String) -> Bool {
        guard s.count == 1, let scalar = s.unicodeScalars.first, scalar.isASCII else { return false }
        let v = scalar.value
        return (48...57).contains(v) || (65...90).contains(v) || (97...122).contains(v)
    }

    func measureSize(forWidth width: CGFloat) -> CGSize {
        ensureLayout(forWidth: width)
        return CGSize(width: width, height: layoutHeight)
    }

    override var intrinsicContentSize: CGSize {
        let width = bounds.width > 0 ? bounds.width : UIScreen.main.bounds.width - 36
        return CGSize(width: UIView.noIntrinsicMetric, height: measureSize(forWidth: width).height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if abs(bounds.width - layoutWidth) > 0.5, bounds.width > 0 {
            ensureLayout(forWidth: bounds.width)
            if #unavailable(iOS 16.0) { invalidateIntrinsicContentSize() }
            setNeedsDisplay()
        }
    }

    private func ensureLayout(forWidth width: CGFloat) {
        let safeWidth = max(60, width)
        if abs(safeWidth - layoutWidth) <= 0.5 && !laidOutCells.isEmpty {
            return
        }
        layoutWidth = safeWidth

        guard !sourceCells.isEmpty else {
            laidOutCells = []
            layoutHeight = verticalInset * 2 + hanziFont.lineHeight
            return
        }

        let maxX = safeWidth - horizontalInset
        let hanziLineH = ceil(hanziFont.lineHeight)
        let pinyinLineH: CGFloat = showPinyin ? ceil(basePinyinFont.lineHeight) : 0
        let pyHzGap: CGFloat = showPinyin ? 2.5 : 0
        let rowHeight = pinyinLineH + pyHzGap + hanziLineH
        let rowStep = rowHeight + CGFloat(lineSpacing)

        let normalGap: CGFloat = showPinyin ? (isChildMode ? 4.5 : 3.5) : 0.8
        let punctGap: CGFloat = showPinyin ? 1.5 : 0.5

        struct PendingItem {
            let cell: SourceCell
            let cellW: CGFloat
            let pyFont: UIFont
            let gapAfter: CGFloat
        }

        // 先为每个单元测算标准尺寸（超宽音节自动微缩）
        var pending: [PendingItem] = []
        pending.reserveCapacity(sourceCells.count)
        let minPySize = max(9.5, basePinyinFont.pointSize * 0.78)

        for cell in sourceCells {
            if cell.isWhitespace {
                let w = ceil(hanziFont.pointSize * 0.28)
                pending.append(PendingItem(cell: cell, cellW: w, pyFont: basePinyinFont, gapAfter: 0))
                continue
            }

            let hzSize = (cell.origin as NSString).size(withAttributes: [.font: hanziFont])
            let hzW = ceil(hzSize.width)

            if showPinyin && cell.isChinese && !cell.pinyin.isEmpty {
                var chosenFont = basePinyinFont
                var pyW = ceil((cell.pinyin as NSString).size(withAttributes: [.font: chosenFont]).width)
                let maxAllowedWithoutShrink = max(hzW * 1.22, hanziFont.pointSize * 1.15)
                if pyW > maxAllowedWithoutShrink && pyW > 0 {
                    let ratio = maxAllowedWithoutShrink / pyW
                    let shrunkSize = max(minPySize, floor(basePinyinFont.pointSize * ratio * 10) / 10)
                    chosenFont = PinyinFont.uiFont(size: shrunkSize)
                    pyW = ceil((cell.pinyin as NSString).size(withAttributes: [.font: chosenFont]).width)
                }
                let cellW = max(hzW, pyW) + 2.0
                pending.append(PendingItem(cell: cell, cellW: cellW, pyFont: chosenFont, gapAfter: normalGap))
            } else if cell.isPunctuation {
                let minPunctW = max(hzW, hanziFont.pointSize * (showPinyin ? 0.62 : 0.48))
                pending.append(PendingItem(cell: cell, cellW: minPunctW, pyFont: basePinyinFont, gapAfter: punctGap))
            } else {
                let cellW = hzW + (showPinyin ? 1.5 : 0.4)
                pending.append(PendingItem(cell: cell, cellW: cellW, pyFont: basePinyinFont, gapAfter: normalGap * 0.7))
            }
        }

        // 分行与标点避头尾
        var lines: [[PendingItem]] = [[]]
        var curX = horizontalInset

        for (i, item) in pending.enumerated() {
            if item.cell.origin == "\n" {
                lines.append([])
                curX = horizontalInset
                continue
            }

            // 行首跳过纯空格
            if lines[lines.count - 1].isEmpty && item.cell.isWhitespace {
                continue
            }

            let willOverflow = (curX + item.cellW) > maxX
            if willOverflow && !lines[lines.count - 1].isEmpty {
                if item.cell.isNoLineStart {
                    // 若只轻微溢出，保留在本行末尾；否则将前一格一起带入新行
                    if curX + item.cellW <= maxX + hanziFont.pointSize * 0.55 {
                        lines[lines.count - 1].append(item)
                        curX += item.cellW + item.gapAfter
                        continue
                    } else if let prev = lines[lines.count - 1].last, !prev.cell.isNoLineEnd && !prev.cell.isWhitespace {
                        lines[lines.count - 1].removeLast()
                        lines.append([prev, item])
                        curX = horizontalInset + prev.cellW + prev.gapAfter + item.cellW + item.gapAfter
                        continue
                    }
                }
                lines.append([item])
                curX = horizontalInset + item.cellW + item.gapAfter
            } else {
                // 避行尾：左引号/左书名号等不孤立留在本行最末
                if item.cell.isNoLineEnd && !lines[lines.count - 1].isEmpty && i + 1 < pending.count {
                    let nextW = pending[i + 1].cellW
                    if curX + item.cellW + item.gapAfter + nextW > maxX {
                        lines.append([item])
                        curX = horizontalInset + item.cellW + item.gapAfter
                        continue
                    }
                }
                lines[lines.count - 1].append(item)
                curX += item.cellW + item.gapAfter
            }
        }

        while lines.last?.isEmpty == true && lines.count > 1 {
            lines.removeLast()
        }

        // 生成最终坐标
        var laidOut: [LaidOutCell] = []
        laidOut.reserveCapacity(pending.count)

        for (lineIdx, row) in lines.enumerated() {
            var x = horizontalInset
            let topY = verticalInset + CGFloat(lineIdx) * rowStep
            for item in row {
                let cellRect = CGRect(x: x, y: topY, width: item.cellW, height: rowHeight)
                let pinyinRect = CGRect(x: x - 1, y: topY, width: item.cellW + 2, height: pinyinLineH)
                let hanziRect = CGRect(x: x, y: topY + pinyinLineH + pyHzGap, width: item.cellW, height: hanziLineH)
                laidOut.append(LaidOutCell(
                    source: item.cell,
                    lineIndex: lineIdx,
                    cellRect: cellRect,
                    pinyinRect: pinyinRect,
                    hanziRect: hanziRect,
                    pinyinFont: item.pyFont
                ))
                x += item.cellW + item.gapAfter
            }
        }

        self.laidOutCells = laidOut
        let totalRows = max(1, lines.count)
        self.layoutHeight = verticalInset * 2 + CGFloat(totalRows - 1) * rowStep + rowHeight
    }

    override func draw(_ rect: CGRect) {
        let targetWidth = bounds.width > 0 ? bounds.width : layoutWidth
        ensureLayout(forWidth: targetWidth)
        guard !laidOutCells.isEmpty else { return }

        // 1. 绘制当前朗读句子高亮背景
        if highlightActiveSentenceBox, let activeSentenceId {
            let activeCells = laidOutCells.filter { $0.source.sentence.id == activeSentenceId }
            if !activeCells.isEmpty {
                let grouped = Dictionary(grouping: activeCells, by: \.lineIndex)
                let bgColor = UIColor(theme.highlightBackground)
                bgColor.setFill()
                for (_, rowCells) in grouped {
                    guard let first = rowCells.first, let last = rowCells.last else { continue }
                    let minX = first.cellRect.minX - 3
                    let maxX = last.cellRect.maxX + 3
                    let minY = first.cellRect.minY - 2
                    let maxY = first.cellRect.maxY + 2
                    let box = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
                    UIBezierPath(roundedRect: box, cornerRadius: 7).fill()
                }
            }
        }

        let baseHanziColor = textColorOverride ?? UIColor(theme.textColor)
        let basePinyinColor = textColorOverride?.withAlphaComponent(0.76) ?? UIColor(theme.secondaryTextColor)
        let activeCursorColor = UIColor(BrandPalette.clownfishOrange)

        let pyPara = NSMutableParagraphStyle()
        pyPara.alignment = .center
        pyPara.lineBreakMode = .byClipping

        let hzPara = NSMutableParagraphStyle()
        hzPara.alignment = .center
        hzPara.lineBreakMode = .byClipping

        for cell in laidOutCells {
            if cell.source.isWhitespace { continue }

            let isActiveSentence = cell.source.sentence.id == activeSentenceId
            let isSpokenWord: Bool = {
                guard isActiveSentence, let spokenIdx = activeSpokenCharIndex else { return false }
                return spokenIdx >= cell.source.sentenceCharStart && spokenIdx < cell.source.sentenceCharEnd
            }()

            if isSpokenWord && cell.source.isChinese {
                let spotRect = cell.cellRect.insetBy(dx: -2, dy: -1.5)
                activeCursorColor.withAlphaComponent(theme == .night ? 0.28 : 0.16).setFill()
                UIBezierPath(roundedRect: spotRect, cornerRadius: 6).fill()
            }

            if showPinyin && cell.source.isChinese && !cell.source.pinyin.isEmpty {
                let pyColor = isSpokenWord ? activeCursorColor : basePinyinColor
                let pyAttrs: [NSAttributedString.Key: Any] = [
                    .font: cell.pinyinFont,
                    .foregroundColor: pyColor,
                    .paragraphStyle: pyPara
                ]
                let pyH = cell.pinyinFont.lineHeight
                let pyY = cell.pinyinRect.minY + max(0, (cell.pinyinRect.height - pyH) * 0.5)
                let drawPyRect = CGRect(x: cell.pinyinRect.minX, y: pyY, width: cell.pinyinRect.width, height: ceil(pyH))
                (cell.source.pinyin as NSString).draw(in: drawPyRect, withAttributes: pyAttrs)
            }

            let hzColor = (isSpokenWord && cell.source.isChinese) ? activeCursorColor : baseHanziColor
            let hzAttrs: [NSAttributedString.Key: Any] = [
                .font: hanziFont,
                .foregroundColor: hzColor,
                .paragraphStyle: hzPara
            ]
            (cell.source.origin as NSString).draw(in: cell.hanziRect, withAttributes: hzAttrs)
        }
    }

    private func cell(at point: CGPoint) -> LaidOutCell? {
        for cell in laidOutCells {
            let hitRect = cell.cellRect.insetBy(dx: -2, dy: -3)
            if hitRect.contains(point) {
                return cell
            }
        }
        return nil
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        let pt = recognizer.location(in: self)
        guard let hit = cell(at: pt) else { return }
        if isChildMode && hit.source.isChinese {
            triggerCharacterCard(for: hit)
        } else {
            onTapSentence?(hit.source.sentence)
        }
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began else { return }
        let pt = recognizer.location(in: self)
        guard let hit = cell(at: pt), hit.source.isChinese else { return }
        let feedback = UIImpactFeedbackGenerator(style: .medium)
        feedback.impactOccurred()
        triggerCharacterCard(for: hit)
    }

    private func triggerCharacterCard(for cell: LaidOutCell) {
        let ch = cell.source.origin
        let all = PinyinService.shared.allPinyins(for: ch)
        let py = cell.source.pinyin.isEmpty ? (all.first ?? "") : cell.source.pinyin
        let payload = CharacterTapPayload(
            character: ch,
            pinyin: py,
            allPinyins: all,
            sentence: cell.source.sentence,
            bookId: bookId,
            bookTitle: bookTitle,
            chapterId: chapterId
        )
        onTapCharacter?(payload)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        cell(at: touch.location(in: self)) != nil
    }
}
