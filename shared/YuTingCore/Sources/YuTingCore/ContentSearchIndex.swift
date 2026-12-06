import Foundation

/// 轻量对齐文件解码结构（跳过不需要的 `spokenText`/`prosody`/`endMs`/`charStart`/`charEnd`），用于高速建索引。
public struct LightweightAlignment: Decodable, Sendable {
    public struct Sentence: Decodable, Sendable {
        public let id: String
        public let displayText: String
        public let startMs: Int

        enum CodingKeys: String, CodingKey {
            case id
            case displayText = "display_text"
            case startMs = "start_ms"
        }
    }

    public struct Paragraph: Decodable, Sendable {
        public let id: String
        public let sentences: [Sentence]
    }

    public let chapterId: String
    public let paragraphs: [Paragraph]

    enum CodingKeys: String, CodingKey {
        case chapterId = "chapter_id"
        case paragraphs
    }
}

public struct IndexedSentenceRecord: Equatable, Sendable {
    public let bookId: String
    public let bookTitle: String
    public let chapterId: String
    public let chapterTitle: String
    public let chapterIndex: Int
    public let paragraphId: String
    public let sentenceId: String
    public let startMs: Int
    public let displayText: String
    public let foldedText: String
}

public struct IndexedSearchHit: Equatable, Sendable {
    public let record: IndexedSentenceRecord
    public let snippet: String
}

public struct BookChapterSource: Sendable {
    public let bookId: String
    public let bookTitle: String
    public let chapterId: String
    public let chapterTitle: String
    public let chapterIndex: Int
    public let alignmentURL: URL

    public init(bookId: String, bookTitle: String, chapterId: String, chapterTitle: String, chapterIndex: Int, alignmentURL: URL) {
        self.bookId = bookId
        self.bookTitle = bookTitle
        self.chapterId = chapterId
        self.chapterTitle = chapterTitle
        self.chapterIndex = chapterIndex
        self.alignmentURL = alignmentURL
    }
}

/// 常驻内存的倒排全文索引：支持按章节 `mtime` 增量失效更新、多词 AND 精确过滤以及无偏移错位摘要生成。
public final class BookSearchIndex: @unchecked Sendable {
    private struct ChapterCacheKey: Hashable {
        let bookId: String
        let chapterId: String
    }

    private struct IndexedChapterEntry {
        let mtime: TimeInterval
        let recordIDs: [Int]
    }

    private var records: [IndexedSentenceRecord] = []
    private var postings: [String: [Int]] = [:] // token -> sorted record IDs
    private var chapterCache: [ChapterCacheKey: IndexedChapterEntry] = [:]
    private let decoder = JSONDecoder()

    public init() {}

    public func clear() {
        records.removeAll()
        postings.removeAll()
        chapterCache.removeAll()
    }

    /// 增量同步章节文件集合（仅读取新增或 mtime 变化的 `alignment.json`）。
    public func sync(chapters: [BookChapterSource]) {
        let activeKeys = Set(chapters.map { ChapterCacheKey(bookId: $0.bookId, chapterId: $0.chapterId) })
        var needsFullRebuild = chapterCache.keys.contains { !activeKeys.contains($0) }

        var pendingLoad: [(BookChapterSource, TimeInterval)] = []
        for ch in chapters {
            let key = ChapterCacheKey(bookId: ch.bookId, chapterId: ch.chapterId)
            let attrs = try? FileManager.default.attributesOfItem(atPath: ch.alignmentURL.path)
            let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            if let existing = chapterCache[key] {
                if existing.mtime != mtime {
                    needsFullRebuild = true
                    pendingLoad.append((ch, mtime))
                }
            } else {
                pendingLoad.append((ch, mtime))
            }
        }

        if needsFullRebuild {
            // 若存在删章或改章，压缩重建一次，保持索引紧致无幽灵记录。
            records.removeAll(keepingCapacity: true)
            postings.removeAll(keepingCapacity: true)
            chapterCache.removeAll(keepingCapacity: true)
            for ch in chapters {
                let attrs = try? FileManager.default.attributesOfItem(atPath: ch.alignmentURL.path)
                let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                indexChapter(ch, mtime: mtime)
            }
            return
        }

        for (ch, mtime) in pendingLoad {
            indexChapter(ch, mtime: mtime)
        }
    }

    private func indexChapter(_ ch: BookChapterSource, mtime: TimeInterval) {
        let key = ChapterCacheKey(bookId: ch.bookId, chapterId: ch.chapterId)
        guard let data = try? Data(contentsOf: ch.alignmentURL),
              let alignment = try? decoder.decode(LightweightAlignment.self, from: data) else {
            return
        }
        var ids: [Int] = []
        for para in alignment.paragraphs {
            for sentence in para.sentences {
                let folded = Self.fold(sentence.displayText)
                let recordID = records.count
                records.append(IndexedSentenceRecord(
                    bookId: ch.bookId,
                    bookTitle: ch.bookTitle,
                    chapterId: ch.chapterId,
                    chapterTitle: ch.chapterTitle,
                    chapterIndex: ch.chapterIndex,
                    paragraphId: para.id,
                    sentenceId: sentence.id,
                    startMs: sentence.startMs,
                    displayText: sentence.displayText,
                    foldedText: folded
                ))
                ids.append(recordID)
                for token in Self.tokens(for: folded) {
                    postings[token, default: []].append(recordID)
                }
            }
        }
        chapterCache[key] = IndexedChapterEntry(mtime: mtime, recordIDs: ids)
    }

    /// 内存倒排索引检索：多关键词取交集后精确验证子串，按 `maxResults` 上限快速返回。
    public func search(query: String, bookId: String? = nil, maxResults: Int = 80) -> [IndexedSearchHit] {
        let keywords = query
            .components(separatedBy: .whitespacesAndNewlines)
            .map { Self.fold($0) }
            .filter { !$0.isEmpty }
        guard !keywords.isEmpty else { return [] }

        // 对所有关键词抽取查询 token 并按 postings 长度升序求交集
        var postingLists: [[Int]] = []
        for kw in keywords {
            let kwTokens = Self.tokens(for: kw)
            if kwTokens.isEmpty { continue }
            for tk in kwTokens {
                guard let list = postings[tk], !list.isEmpty else {
                    return []
                }
                postingLists.append(list)
            }
        }

        let candidateIDs: [Int]
        if let first = postingLists.sorted(by: { $0.count < $1.count }).first {
            var current = first
            for list in postingLists.sorted(by: { $0.count < $1.count }).dropFirst() {
                current = Self.intersectSorted(current, list)
                if current.isEmpty { return [] }
            }
            candidateIDs = current
        } else {
            candidateIDs = Array(0..<records.count)
        }

        var hits: [IndexedSearchHit] = []
        hits.reserveCapacity(min(maxResults, candidateIDs.count))
        for rid in candidateIDs {
            let rec = records[rid]
            if let bookId, rec.bookId != bookId { continue }
            var allMatched = true
            for kw in keywords where !rec.foldedText.contains(kw) {
                allMatched = false
                break
            }
            guard allMatched else { continue }
            let snippet = Self.makeSnippet(text: rec.displayText, keywords: keywords)
            hits.append(IndexedSearchHit(record: rec, snippet: snippet))
            if hits.count >= maxResults { break }
        }
        return hits
    }

    public static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func intersectSorted(_ a: [Int], _ b: [Int]) -> [Int] {
        var result: [Int] = []
        result.reserveCapacity(min(a.count, b.count))
        var i = 0, j = 0
        while i < a.count && j < b.count {
            if a[i] == b[j] {
                result.append(a[i])
                i += 1
                j += 1
            } else if a[i] < b[j] {
                i += 1
            } else {
                j += 1
            }
        }
        return result
    }

    /// 提取用于倒排索引的去重 token：对相邻字符生成 2-gram，对单字符（处理单字查询）也建索引。
    static func tokens(for foldedText: String) -> Set<String> {
        let chars = Array(foldedText.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
        guard !chars.isEmpty else { return [] }
        var set = Set<String>()
        if chars.count == 1 {
            set.insert(String(chars[0]))
            return set
        }
        for i in 0..<chars.count {
            let single = String(chars[i])
            if chars[i].value >= 0x4E00 { // 中文单字支持单字搜索
                set.insert(single)
            }
            if i + 1 < chars.count {
                var bg = single
                bg.unicodeScalars.append(chars[i + 1])
                set.insert(bg)
            }
        }
        if set.isEmpty {
            set.insert(String(chars[0]))
        }
        return set
    }

    /// 摘要裁切：使用实际命中的 `anchorRange` 字符宽度定位窗口，修复长第 2 关键词被 `keywords[0].count` 截断的 Bug。
    public static func makeSnippet(text: String, keywords: [String], maxLength: Int = 56) -> String {
        let chars = Array(text)
        let totalChars = chars.count
        guard totalChars > maxLength else { return text }

        let folded = fold(text)
        var earliestStart = Int.max
        var earliestLength = 0

        for kw in keywords where !kw.isEmpty {
            if let range = folded.range(of: kw) {
                let startOffset = folded[..<range.lowerBound].count
                let matchLen = folded[range].count
                if startOffset < earliestStart {
                    earliestStart = startOffset
                    earliestLength = matchLen
                }
            }
        }

        if earliestStart == Int.max {
            return String(chars.prefix(maxLength)) + "…"
        }

        let contextBefore = max(6, (maxLength - earliestLength) / 3)
        let startIdx = max(0, earliestStart - contextBefore)
        let endIdx = min(totalChars, max(startIdx + maxLength, earliestStart + earliestLength + 4))
        let clampedStart = max(0, min(startIdx, max(0, endIdx - maxLength)))
        let slice = String(chars[clampedStart..<endIdx])
        let prefix = clampedStart > 0 ? "…" : ""
        let suffix = endIdx < totalChars ? "…" : ""
        return prefix + slice + suffix
    }
}
