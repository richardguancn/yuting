import Foundation

public struct NormalizedHighlightRange: Equatable, Hashable, Sendable {
    public let charStart: Int
    public let charEnd: Int

    /// 强不变量：`0 <= charStart < charEnd`（先 clamp `charStart`，再用归一化后的 `charStart` 夹紧 `charEnd`）。
    public init(start: Int, end: Int) {
        let s = max(0, start)
        let e = max(s + 1, end)
        self.charStart = s
        self.charEnd = e
    }
}

public protocol IndexedHighlight {
    var id: UUID { get }
    var bookId: String { get }
    var chapterId: String { get }
    var paragraphId: String { get }
    var charStart: Int { get }
    var charEnd: Int { get }
    var createdAt: Date { get }
}

/// 分层三级索引 `[bookId: [chapterId: [paragraphId: [Item]]]]`：
/// 使章节/段落渲染查询从 O(H) / O(P*H) 降至 O(1) 哈希查找（100x–500x）。
public struct HighlightLookupIndex<Item: IndexedHighlight>: Sendable where Item: Sendable {
    public struct DedupeKey: Hashable, Sendable {
        public let bookId: String
        public let chapterId: String
        public let paragraphId: String
        public let charStart: Int
        public let charEnd: Int
    }

    private(set) var items: [Item] = []
    private var byBook: [String: [Item]] = [:]
    private var byBookChapter: [String: [String: [Item]]] = [:]
    private var byParagraph: [String: [String: [String: [Item]]]] = [:]
    private var dedupeSet: Set<DedupeKey> = []

    public init(items: [Item] = []) {
        rebuild(from: items)
    }

    public var allItems: [Item] { items }

    public mutating func rebuild(from source: [Item]) {
        items = source
        byBook.removeAll(keepingCapacity: true)
        byBookChapter.removeAll(keepingCapacity: true)
        byParagraph.removeAll(keepingCapacity: true)
        dedupeSet.removeAll(keepingCapacity: true)

        for item in source {
            insertIntoIndices(item)
        }
        sortIndices()
    }

    public func containsDuplicate(bookId: String, chapterId: String, paragraphId: String, start: Int, end: Int) -> Item? {
        let norm = NormalizedHighlightRange(start: start, end: end)
        let key = DedupeKey(
            bookId: bookId,
            chapterId: chapterId,
            paragraphId: paragraphId,
            charStart: norm.charStart,
            charEnd: norm.charEnd
        )
        guard dedupeSet.contains(key) else { return nil }
        return byParagraph[bookId]?[chapterId]?[paragraphId]?.first {
            $0.charStart == norm.charStart && $0.charEnd == norm.charEnd
        }
    }

    /// 插入新划线（需调用方已做去重检查或借助 `containsDuplicate` 检查）。
    public mutating func insert(_ item: Item) {
        items.insert(item, at: 0)
        insertIntoIndices(item)
        byParagraph[item.bookId]?[item.chapterId]?[item.paragraphId]?.sort { $0.charStart < $1.charStart }
        byBookChapter[item.bookId]?[item.chapterId]?.sort { $0.createdAt > $1.createdAt }
        byBook[item.bookId]?.sort { $0.createdAt > $1.createdAt }
    }

    public mutating func replaceAll(_ newItems: [Item]) {
        rebuild(from: newItems)
    }

    public func query(bookId: String) -> [Item] {
        byBook[bookId] ?? []
    }

    public func query(bookId: String, chapterId: String) -> [Item] {
        byBookChapter[bookId]?[chapterId] ?? []
    }

    public func query(bookId: String, chapterId: String, paragraphId: String) -> [Item] {
        byParagraph[bookId]?[chapterId]?[paragraphId] ?? []
    }

    private mutating func insertIntoIndices(_ item: Item) {
        let key = DedupeKey(
            bookId: item.bookId,
            chapterId: item.chapterId,
            paragraphId: item.paragraphId,
            charStart: item.charStart,
            charEnd: item.charEnd
        )
        dedupeSet.insert(key)
        byBook[item.bookId, default: []].append(item)
        byBookChapter[item.bookId, default: [:]][item.chapterId, default: []].append(item)
        byParagraph[item.bookId, default: [:]][item.chapterId, default: [:]][item.paragraphId, default: []].append(item)
    }

    private mutating func sortIndices() {
        for bookId in byBook.keys {
            byBook[bookId]?.sort { $0.createdAt > $1.createdAt }
        }
        for bookId in byBookChapter.keys {
            for chapterId in byBookChapter[bookId]?.keys ?? [:].keys {
                byBookChapter[bookId]?[chapterId]?.sort { $0.createdAt > $1.createdAt }
            }
        }
        for bookId in byParagraph.keys {
            for chapterId in byParagraph[bookId]?.keys ?? [:].keys {
                for paraId in byParagraph[bookId]?[chapterId]?.keys ?? [:].keys {
                    byParagraph[bookId]?[chapterId]?[paraId]?.sort { $0.charStart < $1.charStart }
                }
            }
        }
    }
}
