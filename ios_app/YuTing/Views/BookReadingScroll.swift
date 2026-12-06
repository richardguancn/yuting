import SwiftUI
import UIKit

struct ReadingBlockFrame: Equatable {
    let position: BookReadingPosition
    let minY: CGFloat
    let maxY: CGFloat
}

enum ReadingViewport {
    static let name = "bookReadingViewport"
}

struct ReadingBlockFrames: PreferenceKey {
    static var defaultValue: [ReadingBlockFrame] { [] }

    static func reduce(value: inout [ReadingBlockFrame], nextValue: () -> [ReadingBlockFrame]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    func readingBlock(at position: BookReadingPosition) -> some View {
        background {
            GeometryReader { geometry in
                let frame = geometry.frame(in: .named(ReadingViewport.name))
                Color.clear.preference(
                    key: ReadingBlockFrames.self,
                    value: [ReadingBlockFrame(position: position, minY: frame.minY, maxY: frame.maxY)]
                )
            }
        }
        .id(position)
    }
}

/// 阅读器章节对齐缓存：支持后台异步解码与 LRU 内存淘汰（上限 12 章），避免长篇整本加载引发 OOM 或主线程卡顿。
@MainActor
final class ReaderChapterCache: ObservableObject {
    enum Content {
        case available(ChapterAlignment, sentences: [SentenceItem])
        case unavailable
    }

    @Published private var chapters: [String: Content] = [:]
    private var accessOrder: [String] = []
    private var loadingKeys: Set<String> = []
    private let maxAvailableChapters = 12

    func content(for chapter: ChapterMeta) -> Content? {
        if let hit = chapters[chapter.alignmentFile] {
            touchKey(chapter.alignmentFile)
            return hit
        }
        return nil
    }

    func load(_ chapter: ChapterMeta, bookId: String, library: BookLibraryStore) {
        guard chapters[chapter.alignmentFile] == nil else {
            touchKey(chapter.alignmentFile)
            return
        }
        if let alignment = library.loadAlignment(bookId: bookId, chapter: chapter) {
            store(alignment, for: chapter)
        } else {
            chapters[chapter.alignmentFile] = .unavailable
        }
    }

    func loadAsync(_ chapter: ChapterMeta, bookId: String, library: BookLibraryStore) async {
        let key = chapter.alignmentFile
        if chapters[key] != nil {
            touchKey(key)
            return
        }
        guard !loadingKeys.contains(key) else { return }
        loadingKeys.insert(key)
        defer { loadingKeys.remove(key) }

        let alignment = await library.loadAlignmentAsync(bookId: bookId, alignmentFile: key)
        if let alignment {
            store(alignment, for: chapter)
        } else {
            chapters[key] = .unavailable
        }
    }

    func store(_ alignment: ChapterAlignment, for chapter: ChapterMeta) {
        let key = chapter.alignmentFile
        if case let .available(previous, _) = chapters[key], previous == alignment {
            touchKey(key)
            return
        }
        chapters[key] = .available(alignment, sentences: alignment.flattenedSentences())
        touchKey(key)
        evictIfNeeded()
    }

    func retryUnavailable() {
        let unavailable = chapters.compactMap { path, content in
            if case .unavailable = content { return path }
            return nil
        }
        for path in unavailable {
            chapters[path] = nil
            accessOrder.removeAll { $0 == path }
        }
    }

    func invalidateAll() {
        chapters.removeAll()
        accessOrder.removeAll()
        loadingKeys.removeAll()
    }

    private func touchKey(_ key: String) {
        accessOrder.removeAll { $0 == key }
        accessOrder.append(key)
    }

    private func evictIfNeeded() {
        var availableCount = chapters.values.reduce(into: 0) { count, item in
            if case .available = item { count += 1 }
        }
        while availableCount > maxAvailableChapters, !accessOrder.isEmpty {
            let oldest = accessOrder.removeFirst()
            if case .available = chapters[oldest] {
                chapters.removeValue(forKey: oldest)
                availableCount -= 1
            }
        }
    }
}

@MainActor
final class ReaderPageNavigator {
    enum Direction: Equatable {
        case previous, next

        var sign: CGFloat { self == .next ? 1 : -1 }
    }

    weak var scrollView: UIScrollView?
    weak var anchor: ReaderScrollAnchor?
    private weak var pageAnimation: UIView?

    @discardableResult
    func turn(_ direction: Direction) -> Bool {
        guard let scrollView, scrollView.bounds.height > 0, anchor?.canTurn == true else { return false }
        let insets = scrollView.adjustedContentInset
        let current = scrollView.contentOffset
        let top = -insets.top
        let bottom = max(top, scrollView.contentSize.height - scrollView.bounds.height + insets.bottom)
        let visibleHeight = scrollView.bounds.height - insets.top - insets.bottom
        let step = max(1, visibleHeight - min(36, visibleHeight * 0.1))
        let destination = min(bottom, max(top, current.y + direction.sign * step))
        guard abs(destination - current.y) > 1 else { return false }

        anchor?.onTurn()
        let feedback = UIImpactFeedbackGenerator(style: .light)
        feedback.impactOccurred()
        pageAnimation?.removeFromSuperview()
        let animation = transitionView(in: scrollView)
        scrollView.setContentOffset(CGPoint(x: current.x, y: destination), animated: false)
        if let animation {
            pageAnimation = animation
            UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                animation.subviews.first?.transform = CGAffineTransform(
                    translationX: -direction.sign * animation.bounds.width, y: 0
                )
            } completion: { [weak self, weak animation] _ in
                animation?.removeFromSuperview()
                if self?.pageAnimation === animation {
                    self?.pageAnimation = nil
                }
            }
        }
        return true
    }

    private func transitionView(in scrollView: UIScrollView) -> UIView? {
        guard !UIAccessibility.isReduceMotionEnabled,
              let parent = scrollView.superview,
              let snapshot = scrollView.snapshotView(afterScreenUpdates: false) else { return nil }
        let clip = UIView(frame: scrollView.convert(scrollView.bounds, to: parent))
        clip.clipsToBounds = true
        clip.isUserInteractionEnabled = false
        clip.accessibilityElementsHidden = true
        snapshot.frame = clip.bounds
        clip.addSubview(snapshot)
        parent.insertSubview(clip, aboveSubview: scrollView)
        return clip
    }
}

struct ReaderScrollViewBridge: UIViewRepresentable {
    let navigator: ReaderPageNavigator
    var canTurn = true
    let onTurn: () -> Void

    func makeUIView(context: Context) -> ReaderScrollAnchor {
        ReaderScrollAnchor(navigator: navigator, canTurn: canTurn, onTurn: onTurn)
    }

    func updateUIView(_ view: ReaderScrollAnchor, context: Context) {
        view.navigator = navigator
        view.canTurn = canTurn
        view.onTurn = onTurn
    }
}

@MainActor
final class ReaderScrollAnchor: UIView, UIGestureRecognizerDelegate {
    weak var navigator: ReaderPageNavigator?
    var canTurn: Bool
    var onTurn: () -> Void
    private weak var attachedScrollView: UIScrollView?
    private lazy var turnGesture = UIPanGestureRecognizer(target: self, action: #selector(turnPage(_:)))
    private lazy var edgeTapGesture = UITapGestureRecognizer(target: self, action: #selector(handleEdgeTap(_:)))

    init(navigator: ReaderPageNavigator, canTurn: Bool, onTurn: @escaping () -> Void) {
        self.navigator = navigator
        self.canTurn = canTurn
        self.onTurn = onTurn
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        turnGesture.delegate = self
        turnGesture.cancelsTouchesInView = false
        turnGesture.maximumNumberOfTouches = 1
        edgeTapGesture.delegate = self
        edgeTapGesture.cancelsTouchesInView = true
        edgeTapGesture.delaysTouchesBegan = false
        edgeTapGesture.delaysTouchesEnded = false
    }

    required init?(coder: NSCoder) { return nil }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if superview == nil {
            detach()
        } else if window != nil {
            DispatchQueue.main.async { [weak self] in self?.attach() }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            detach()
        } else {
            DispatchQueue.main.async { [weak self] in self?.attach() }
        }
    }

    private func detach() {
        attachedScrollView?.removeGestureRecognizer(turnGesture)
        attachedScrollView?.removeGestureRecognizer(edgeTapGesture)
        if navigator?.anchor === self {
            navigator?.scrollView = nil
            navigator?.anchor = nil
        }
        attachedScrollView = nil
    }

    private func attach() {
        guard window != nil, attachedScrollView == nil else { return }
        var ancestor = superview
        while let view = ancestor {
            if let scrollView = view as? UIScrollView {
                attachedScrollView = scrollView
                navigator?.scrollView = scrollView
                navigator?.anchor = self
                scrollView.addGestureRecognizer(turnGesture)
                scrollView.addGestureRecognizer(edgeTapGesture)
                return
            }
            ancestor = view.superview
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === edgeTapGesture else { return true }
        guard canTurn, let scrollView = attachedScrollView, scrollView.bounds.width > 0 else { return false }
        var currentView: UIView? = touch.view
        while let view = currentView, view !== scrollView {
            if view is UIControl { return false }
            currentView = view.superview
        }
        let x = touch.location(in: scrollView).x
        let edgeWidth = scrollView.bounds.width * 0.22
        return x <= edgeWidth || x >= scrollView.bounds.width - edgeWidth
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === edgeTapGesture {
            return canTurn
        }
        guard canTurn, let scrollView = attachedScrollView else { return false }
        let speed = turnGesture.velocity(in: scrollView)
        let startX = turnGesture.location(in: scrollView).x - turnGesture.translation(in: scrollView).x
        return startX > 28 && abs(speed.x) > abs(speed.y) * 1.4
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other === attachedScrollView?.panGestureRecognizer
    }

    @objc private func turnPage(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .ended, let scrollView = attachedScrollView else { return }
        let distance = gesture.translation(in: scrollView)
        guard abs(distance.x) >= 42, abs(distance.x) > abs(distance.y) * 1.3 else { return }
        navigator?.turn(distance.x < 0 ? .next : .previous)
    }

    @objc private func handleEdgeTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended,
              let scrollView = attachedScrollView,
              scrollView.bounds.width > 0 else { return }
        let x = gesture.location(in: scrollView).x
        let edgeWidth = scrollView.bounds.width * 0.22
        if x <= edgeWidth {
            navigator?.turn(.previous)
        } else if x >= scrollView.bounds.width - edgeWidth {
            navigator?.turn(.next)
        }
    }
}
