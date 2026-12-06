import SwiftUI
import UIKit

/// 儿童模式活动句子逐字跟读包装：仅观察 `PlaybackProgressModel` 以降低主视图重绘频率。
struct ChildActivePinyinParagraphWrapper: View {
    let bookId: String
    let bookTitle: String
    let chapterId: String
    let paragraph: ParagraphItem
    let activeSentence: SentenceItem?
    @ObservedObject var progress: PlaybackProgressModel
    let fontSize: Double
    let lineSpacing: Double
    let showPinyin: Bool
    let isChildMode: Bool
    let theme: ReaderTheme
    let onTapSentence: (SentenceItem) -> Void
    let onTapCharacter: (CharacterTapPayload) -> Void

    private var spokenCharIndex: Int? {
        guard let sentence = activeSentence else { return nil }
        let total = sentence.displayText.count
        guard total > 0 else { return nil }
        let span = max(1, sentence.endMs - sentence.startMs)
        let elapsed = progress.currentMs - sentence.startMs
        let ratio = min(1.0, max(0.0, Double(elapsed) / Double(span)))
        return min(total - 1, max(0, Int(floor(Double(total) * ratio))))
    }

    var body: some View {
        PinyinParagraphView(
            bookId: bookId,
            bookTitle: bookTitle,
            chapterId: chapterId,
            paragraph: paragraph,
            activeSentenceId: activeSentence?.id,
            activeSpokenCharIndex: spokenCharIndex,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            showPinyin: showPinyin,
            isChildMode: isChildMode,
            theme: theme,
            onTapSentence: onTapSentence,
            onTapCharacter: onTapCharacter
        )
    }
}

/// 成人模式 TextKit 段落视图：支持精确划线、朗读高亮、拖拽选区与 Equatable 差分跳过。
struct ParagraphBlockView: View, Equatable {
    let chapterId: String
    let paragraph: ParagraphItem
    let activeSentenceId: String?
    let paragraphHighlights: [BookHighlight]
    let activeSelectionRange: NSRange?
    let fontSize: Double
    let lineSpacing: Double
    let theme: ReaderTheme
    let onTapSentence: (SentenceItem) -> Void
    let onTapHighlight: (BookHighlight) -> Void
    let onSelectRange: (NSRange, String, SentenceItem?) -> Void
    let onDismissSelection: () -> Void

    static nonisolated func == (lhs: ParagraphBlockView, rhs: ParagraphBlockView) -> Bool {
        let lhsContains = lhs.activeSentenceId.map { id in lhs.paragraph.sentences.contains(where: { $0.id == id }) } ?? false
        let rhsContains = rhs.activeSentenceId.map { id in rhs.paragraph.sentences.contains(where: { $0.id == id }) } ?? false
        return lhs.chapterId == rhs.chapterId
            && lhs.paragraph == rhs.paragraph
            && lhsContains == rhsContains
            && (!lhsContains || lhs.activeSentenceId == rhs.activeSentenceId)
            && lhs.paragraphHighlights == rhs.paragraphHighlights
            && lhs.activeSelectionRange == rhs.activeSelectionRange
            && lhs.fontSize == rhs.fontSize
            && lhs.lineSpacing == rhs.lineSpacing
            && lhs.theme == rhs.theme
    }

    var body: some View {
        Group {
            if paragraph.kind == .quote {
                HStack(alignment: .top, spacing: 12) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(BrandPalette.clownfishOrange.opacity(0.7))
                        .frame(width: 3)
                    paragraphTextView
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 12)
                .background(theme.surfaceColor.opacity(0.75), in: RoundedRectangle(cornerRadius: 10))
                .padding(.bottom, 16)
            } else {
                paragraphTextView
                    .padding(.top, paragraph.kind == .subheading ? 16 : 0)
                    .padding(.bottom, paragraph.kind == .heading ? 22 : 15)
            }
        }
    }

    private var paragraphTextView: some View {
        HighlightedParagraphView(
            chapterId: chapterId,
            paragraph: paragraph,
            activeSentenceId: activeSentenceId,
            paragraphHighlights: paragraphHighlights,
            activeSelectionRange: activeSelectionRange,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            theme: theme,
            onTapSentence: onTapSentence,
            onTapHighlight: onTapHighlight,
            onSelectRange: onSelectRange,
            onDismissSelection: onDismissSelection
        )
    }
}

private struct HighlightedParagraphView: UIViewRepresentable {
    let chapterId: String
    let paragraph: ParagraphItem
    let activeSentenceId: String?
    let paragraphHighlights: [BookHighlight]
    let activeSelectionRange: NSRange?
    let fontSize: Double
    let lineSpacing: Double
    let theme: ReaderTheme
    let onTapSentence: (SentenceItem) -> Void
    let onTapHighlight: (BookHighlight) -> Void
    let onSelectRange: (NSRange, String, SentenceItem?) -> Void
    let onDismissSelection: () -> Void

    func makeUIView(context: Context) -> ParagraphTextUIView {
        let view = ParagraphTextUIView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.contentMode = .redraw
        return view
    }

    func updateUIView(_ uiView: ParagraphTextUIView, context: Context) {
        uiView.configure(
            chapterId: chapterId,
            paragraph: paragraph,
            activeSentenceId: activeSentenceId,
            paragraphHighlights: paragraphHighlights,
            activeSelectionRange: activeSelectionRange,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            theme: theme,
            onTapSentence: onTapSentence,
            onTapHighlight: onTapHighlight,
            onSelectRange: onSelectRange,
            onDismissSelection: onDismissSelection
        )
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ParagraphTextUIView, context: Context) -> CGSize? {
        let targetWidth = proposal.width ?? UIScreen.main.bounds.width - 36
        return uiView.measureSize(forWidth: targetWidth)
    }
}

@MainActor
private final class ParagraphTextUIView: UIView, UIGestureRecognizerDelegate {
    private enum DraggingHandle {
        case start
        case end
    }

    private let textStorage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let textContainer = NSTextContainer(size: .zero)

    private var sentenceRanges: [(sentence: SentenceItem, range: NSRange)] = []
    private var activeRange: NSRange?
    private var savedHighlights: [BookHighlight] = []
    private var selectionRange: NSRange?

    private var startHandleHitRect: CGRect = .null
    private var endHandleHitRect: CGRect = .null
    private var draggingHandle: DraggingHandle?

    private var highlightColor: UIColor = .clear
    private var activeFont: UIFont = UIFont.systemFont(ofSize: 19)
    private var onTapSentence: ((SentenceItem) -> Void)?
    private var onTapHighlight: ((BookHighlight) -> Void)?
    private var onSelectRange: ((NSRange, String, SentenceItem?) -> Void)?
    private var onDismissSelection: (() -> Void)?

    private var currentChapterId: String?
    private var currentParagraphId: String?
    private var currentSentencesSignature: String?
    private var currentActiveSentenceId: String?
    private var currentFontSize: Double = 0
    private var currentLineSpacing: Double = 0
    private var currentTheme: ReaderTheme = .paper
    private var lastLayoutWidth: CGFloat = 0

    private let horizontalInset: CGFloat = 4.0
    private let verticalInset: CGFloat = 4.0

    private var panGesture: UIPanGestureRecognizer!

    override init(frame: CGRect) {
        super.init(frame: frame)
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        addGestureRecognizer(tap)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        longPress.delegate = self
        addGestureRecognizer(longPress)

        panGesture = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        panGesture.delegate = self
        addGestureRecognizer(panGesture)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        chapterId: String,
        paragraph: ParagraphItem,
        activeSentenceId: String?,
        paragraphHighlights: [BookHighlight],
        activeSelectionRange: NSRange?,
        fontSize: Double,
        lineSpacing: Double,
        theme: ReaderTheme,
        onTapSentence: @escaping (SentenceItem) -> Void,
        onTapHighlight: @escaping (BookHighlight) -> Void,
        onSelectRange: @escaping (NSRange, String, SentenceItem?) -> Void,
        onDismissSelection: @escaping () -> Void
    ) {
        self.onTapSentence = onTapSentence
        self.onTapHighlight = onTapHighlight
        self.onSelectRange = onSelectRange
        self.onDismissSelection = onDismissSelection
        self.highlightColor = UIColor(theme.highlightBackground)

        let sig = paragraph.sentences.map { "\($0.id):\($0.displayText)" }.joined(separator: "\u{1F}")
        let needsTextRebuild =
            currentChapterId != chapterId
            || currentParagraphId != paragraph.id
            || currentSentencesSignature != sig
            || currentFontSize != fontSize
            || currentLineSpacing != lineSpacing
            || currentTheme != theme

        if needsTextRebuild {
            currentChapterId = chapterId
            currentParagraphId = paragraph.id
            currentSentencesSignature = sig
            currentFontSize = fontSize
            currentLineSpacing = lineSpacing
            currentTheme = theme

            let font = resolvedFont(kind: paragraph.kind, size: fontSize)
            activeFont = font

            let pStyle = NSMutableParagraphStyle()
            pStyle.lineSpacing = CGFloat(lineSpacing)
            pStyle.lineBreakMode = .byWordWrapping

            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor(theme.textColor),
                .paragraphStyle: pStyle
            ]

            let full = NSMutableAttributedString()
            var ranges: [(SentenceItem, NSRange)] = []
            for (idx, sentence) in paragraph.sentences.enumerated() {
                let start = full.length
                let seg = NSAttributedString(string: sentence.displayText, attributes: attrs)
                full.append(seg)
                let len = full.length - start
                ranges.append((sentence, NSRange(location: start, length: len)))
                if idx + 1 < paragraph.sentences.count {
                    full.append(NSAttributedString(string: " ", attributes: attrs))
                }
            }
            sentenceRanges = ranges
            textStorage.setAttributedString(full)
            invalidateIntrinsicContentSize()
        }

        let highlightsChanged = savedHighlights != paragraphHighlights
        let selectionChanged = selectionRange != activeSelectionRange
        let activeChanged = currentActiveSentenceId != activeSentenceId

        if needsTextRebuild || highlightsChanged || selectionChanged || activeChanged {
            savedHighlights = paragraphHighlights
            selectionRange = activeSelectionRange
            currentActiveSentenceId = activeSentenceId
            if let activeSentenceId,
               let match = sentenceRanges.first(where: { $0.sentence.id == activeSentenceId }) {
                activeRange = match.range
            } else {
                activeRange = nil
            }
            setNeedsDisplay()
        }
    }

    private func resolvedFont(kind: ParagraphKind, size: Double) -> UIFont {
        switch kind {
        case .heading:
            return UIFont(name: "PingFangSC-Semibold", size: CGFloat(size + 6))
                ?? UIFont.systemFont(ofSize: CGFloat(size + 6), weight: .bold)
        case .subheading:
            return UIFont(name: "PingFangSC-Semibold", size: CGFloat(size + 2))
                ?? UIFont.systemFont(ofSize: CGFloat(size + 2), weight: .semibold)
        case .quote:
            return UIFont(name: "PingFangSC-Regular", size: CGFloat(size - 1))
                ?? UIFont.systemFont(ofSize: CGFloat(size - 1), weight: .regular)
        case .body:
            return UIFont(name: "PingFangSC-Regular", size: CGFloat(size))
                ?? UIFont.systemFont(ofSize: CGFloat(size), weight: .regular)
        }
    }

    func measureSize(forWidth width: CGFloat) -> CGSize {
        let usableWidth = max(40, width - horizontalInset * 2)
        textContainer.size = CGSize(width: usableWidth, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        return CGSize(width: width, height: ceil(used.height) + verticalInset * 2)
    }

    override var intrinsicContentSize: CGSize {
        let width = bounds.width > 0 ? bounds.width : UIScreen.main.bounds.width - 36
        return CGSize(width: UIView.noIntrinsicMetric, height: measureSize(forWidth: width).height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if abs(bounds.width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = bounds.width
            if #unavailable(iOS 16.0) { invalidateIntrinsicContentSize() }
            setNeedsDisplay()
        }
    }

    override func draw(_ rect: CGRect) {
        let usableWidth = max(40, bounds.width - horizontalInset * 2)
        textContainer.size = CGSize(width: usableWidth, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)

        let drawOrigin = CGPoint(x: horizontalInset, y: verticalInset)
        let totalLen = textStorage.length

        for item in savedHighlights {
            let safeStart = min(max(0, item.charStart), totalLen)
            let safeEnd = min(max(safeStart, item.charEnd), totalLen)
            let nsRange = NSRange(location: safeStart, length: safeEnd - safeStart)
            guard nsRange.length > 0 else { continue }

            let fillColor = item.color.uiFillColor(for: currentTheme)
            let lineColor = item.color.uiUnderlineColor(for: currentTheme)

            for seg in lineSegments(for: nsRange, origin: drawOrigin) {
                let bgRect = CGRect(
                    x: seg.box.minX - 1.5,
                    y: seg.box.minY,
                    width: seg.box.width + 3,
                    height: seg.box.height
                )
                fillColor.setFill()
                UIBezierPath(roundedRect: bgRect, cornerRadius: 4).fill()

                let underlineRect = CGRect(
                    x: seg.box.minX,
                    y: seg.bottomY + 1.0,
                    width: max(4, seg.box.width),
                    height: 2.2
                )
                lineColor.setFill()
                UIBezierPath(roundedRect: underlineRect, cornerRadius: 1.1).fill()
            }
        }

        if let activeRange, activeRange.length > 0 {
            for seg in lineSegments(for: activeRange, origin: drawOrigin) {
                let highlightRect = CGRect(
                    x: seg.box.minX - 3.5,
                    y: seg.box.minY,
                    width: seg.box.width + 7.0,
                    height: seg.box.height
                )
                highlightColor.setFill()
                UIBezierPath(roundedRect: highlightRect, cornerRadius: 5.5).fill()
            }
        }

        startHandleHitRect = .null
        endHandleHitRect = .null
        var firstSegRect: CGRect?
        var lastSegRect: CGRect?

        if let selectionRange, selectionRange.length > 0 {
            let safeStart = min(max(0, selectionRange.location), totalLen)
            let safeEnd = min(max(safeStart, selectionRange.location + selectionRange.length), totalLen)
            let safeRange = NSRange(location: safeStart, length: safeEnd - safeStart)
            if safeRange.length > 0 {
                let selColor = UIColor(BrandPalette.clownfishOrange).withAlphaComponent(currentTheme == .night ? 0.34 : 0.22)
                for seg in lineSegments(for: safeRange, origin: drawOrigin) {
                    if firstSegRect == nil { firstSegRect = seg.box }
                    lastSegRect = seg.box
                    let bg = CGRect(x: seg.box.minX - 2, y: seg.box.minY, width: seg.box.width + 4, height: seg.box.height)
                    selColor.setFill()
                    UIBezierPath(roundedRect: bg, cornerRadius: 4).fill()
                }
            }
        }

        let allGlyphs = layoutManager.glyphRange(for: textContainer)
        layoutManager.drawGlyphs(forGlyphRange: allGlyphs, at: drawOrigin)

        if let firstRect = firstSegRect, let lastRect = lastSegRect {
            let handleColor = UIColor(BrandPalette.clownfishOrange)
            handleColor.setFill()
            handleColor.setStroke()

            let startX = firstRect.minX
            UIBezierPath(rect: CGRect(x: startX - 1, y: firstRect.minY - 3, width: 2, height: firstRect.height + 3)).fill()
            UIBezierPath(arcCenter: CGPoint(x: startX, y: firstRect.minY - 6), radius: 5.5, startAngle: 0, endAngle: .pi * 2, clockwise: true).fill()
            startHandleHitRect = CGRect(x: startX - 22, y: firstRect.minY - 26, width: 44, height: firstRect.height + 34)

            let endX = lastRect.maxX
            UIBezierPath(rect: CGRect(x: endX - 1, y: lastRect.minY, width: 2, height: lastRect.height + 3)).fill()
            UIBezierPath(arcCenter: CGPoint(x: endX, y: lastRect.maxY + 6), radius: 5.5, startAngle: 0, endAngle: .pi * 2, clockwise: true).fill()
            endHandleHitRect = CGRect(x: endX - 22, y: lastRect.minY - 8, width: 44, height: lastRect.height + 34)
        }
    }

    private func lineSegments(
        for charRange: NSRange,
        origin: CGPoint
    ) -> [(box: CGRect, bottomY: CGFloat)] {
        let lm = layoutManager
        let tc = textContainer
        let font = activeFont
        let vInset = verticalInset
        let glyphRange = lm.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
        var results: [(box: CGRect, bottomY: CGFloat)] = []
        lm.enumerateLineFragments(forGlyphRange: glyphRange) { lineRect, _, _, lineGlyphRange, _ in
            let intersect = NSIntersectionRange(glyphRange, lineGlyphRange)
            guard intersect.length > 0 else { return }

            let segRect = lm.boundingRect(forGlyphRange: intersect, in: tc)
            let glyphLoc = lm.location(forGlyphAt: intersect.location)
            let baselineY = lineRect.minY + glyphLoc.y + vInset
            let topY = baselineY - font.ascender + 0.5
            let bottomY = baselineY - font.descender - 0.5
            let box = CGRect(
                x: origin.x + segRect.minX,
                y: topY,
                width: max(2.0, segRect.width),
                height: max(4.0, bottomY - topY)
            )
            results.append((box: box, bottomY: bottomY))
        }
        return results
    }

    private func charIndex(at point: CGPoint) -> Int? {
        let usableWidth = max(40, bounds.width - horizontalInset * 2)
        textContainer.size = CGSize(width: usableWidth, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)
        guard layoutManager.numberOfGlyphs > 0 else { return nil }

        let textPoint = CGPoint(x: point.x - horizontalInset, y: point.y - verticalInset)
        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(
            for: textPoint,
            in: textContainer,
            fractionOfDistanceThroughGlyph: &fraction
        )
        guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }
        let rawChar = layoutManager.characterIndexForGlyph(at: glyphIndex)
        let nsStr = textStorage.string as NSString
        guard nsStr.length > 0 else { return nil }
        let safeIdx = min(max(0, rawChar), nsStr.length - 1)
        let composed = nsStr.rangeOfComposedCharacterSequence(at: safeIdx)
        return fraction > 0.5 ? composed.location + composed.length : composed.location
    }

    private func hitGlyphCharIndex(at point: CGPoint) -> Int? {
        let usableWidth = max(40, bounds.width - horizontalInset * 2)
        textContainer.size = CGSize(width: usableWidth, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)

        let textPoint = CGPoint(x: point.x - horizontalInset, y: point.y - verticalInset)
        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(
            for: textPoint,
            in: textContainer,
            fractionOfDistanceThroughGlyph: &fraction
        )
        guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }

        let lineRect = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        guard textPoint.x >= lineRect.minX - 6 && textPoint.x <= lineRect.maxX + 6 &&
              textPoint.y >= lineRect.minY - 6 && textPoint.y <= lineRect.maxY + 6 else {
            return nil
        }
        return layoutManager.characterIndexForGlyph(at: glyphIndex)
    }

    private func sentence(at point: CGPoint) -> (sentence: SentenceItem, range: NSRange)? {
        guard let charIndex = hitGlyphCharIndex(at: point) else { return nil }
        return sentenceRanges.first(where: { NSLocationInRange(charIndex, $0.range) })
    }

    private func highlight(at point: CGPoint) -> BookHighlight? {
        guard !savedHighlights.isEmpty, let charIdx = hitGlyphCharIndex(at: point) else { return nil }
        return savedHighlights.first { charIdx >= $0.charStart && charIdx < $0.charEnd }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGesture {
            guard selectionRange != nil else { return false }
            let pt = gestureRecognizer.location(in: self)
            return (!startHandleHitRect.isNull && startHandleHitRect.contains(pt))
                || (!endHandleHitRect.isNull && endHandleHitRect.contains(pt))
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        let pt = touch.location(in: self)
        if gestureRecognizer === panGesture {
            guard selectionRange != nil else { return false }
            return (!startHandleHitRect.isNull && startHandleHitRect.contains(pt))
                || (!endHandleHitRect.isNull && endHandleHitRect.contains(pt))
        }
        if selectionRange != nil {
            return true
        }
        return sentence(at: pt) != nil || highlight(at: pt) != nil
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        if selectionRange != nil {
            onDismissSelection?()
            return
        }
        let pt = recognizer.location(in: self)
        if let hitHighlight = highlight(at: pt) {
            onTapHighlight?(hitHighlight)
            return
        }
        if let hit = sentence(at: pt) {
            onTapSentence?(hit.sentence)
        }
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began else { return }
        let pt = recognizer.location(in: self)
        if let hit = sentence(at: pt) {
            let feedback = UIImpactFeedbackGenerator(style: .medium)
            feedback.impactOccurred()
            let nsStr = textStorage.string as NSString
            let text = nsStr.substring(with: hit.range)
            onSelectRange?(hit.range, text, hit.sentence)
        }
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let currentRange = selectionRange else { return }
        let nsStr = textStorage.string as NSString
        guard nsStr.length > 0 else { return }

        let pt = recognizer.location(in: self)
        switch recognizer.state {
        case .began:
            let distStart = startHandleHitRect.isNull ? .greatestFiniteMagnitude : hypot(pt.x - startHandleHitRect.midX, pt.y - startHandleHitRect.midY)
            let distEnd = endHandleHitRect.isNull ? .greatestFiniteMagnitude : hypot(pt.x - endHandleHitRect.midX, pt.y - endHandleHitRect.midY)
            draggingHandle = distStart <= distEnd ? .start : .end

        case .changed, .ended:
            guard let handle = draggingHandle, let rawTarget = charIndex(at: pt) else { return }
            var start = currentRange.location
            var end = currentRange.location + currentRange.length

            switch handle {
            case .start:
                if rawTarget < end {
                    start = rawTarget
                } else if rawTarget > end {
                    start = end
                    end = rawTarget
                    draggingHandle = .end
                }
            case .end:
                if rawTarget > start {
                    end = rawTarget
                } else if rawTarget < start {
                    end = start
                    start = rawTarget
                    draggingHandle = .start
                }
            }

            start = min(max(0, start), nsStr.length - 1)
            end = min(max(start + 1, end), nsStr.length)

            let startSeq = nsStr.rangeOfComposedCharacterSequence(at: start)
            start = startSeq.location
            if end < nsStr.length {
                let endSeq = nsStr.rangeOfComposedCharacterSequence(at: end)
                if end > endSeq.location && end < endSeq.location + endSeq.length {
                    end = endSeq.location + endSeq.length
                }
            }
            if end <= start {
                end = min(nsStr.length, startSeq.location + startSeq.length)
            }

            let updatedRange = NSRange(location: start, length: max(1, end - start))
            let updatedText = nsStr.substring(with: updatedRange)
            let matchedSentence = sentenceRanges.first { NSIntersectionRange($0.range, updatedRange).length > 0 }?.sentence
            selectionRange = updatedRange
            setNeedsDisplay()
            onSelectRange?(updatedRange, updatedText, matchedSentence)

            if recognizer.state == .ended {
                draggingHandle = nil
            }
        case .cancelled, .failed:
            draggingHandle = nil
        default:
            break
        }
    }
}
