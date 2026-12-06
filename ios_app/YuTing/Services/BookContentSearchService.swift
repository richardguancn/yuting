import Foundation
import SwiftUI

struct BookSearchHit: Identifiable, Hashable, Sendable {
    let id: String
    let bookId: String
    let bookTitle: String
    let bookAuthor: String
    let chapterId: String
    let chapterTitle: String
    let paragraphId: String
    let sentenceId: String
    let audioStartMs: Int
    let snippet: String
}

struct BookSearchResult: Sendable {
    let matchedBooks: [BookManifest]
    let hits: [BookSearchHit]
    let truncated: Bool
}

/// 内存常驻全文倒排索引协调器（按章节 mtime 自动增量更新）。
private actor SearchIndexCoordinator {
    static let shared = SearchIndexCoordinator()
    private let index = BookSearchIndex()

    func search(
        query: String,
        books: [BookManifest],
        rootDirectory: URL,
        onlyChapterId: String?,
        maxTotalHits: Int
    ) -> [IndexedSearchHit] {
        var sources: [BookChapterSource] = []
        for book in books {
            let bookDir = rootDirectory.appendingPathComponent(book.bookId, isDirectory: true)
            for chapter in book.chapters {
                let alignURL = bookDir.appendingPathComponent(chapter.alignmentFile)
                if FileManager.default.fileExists(atPath: alignURL.path) {
                    sources.append(BookChapterSource(
                        bookId: book.bookId,
                        bookTitle: book.title,
                        chapterId: chapter.id,
                        chapterTitle: chapter.title,
                        chapterIndex: chapter.index,
                        alignmentURL: alignURL
                    ))
                }
            }
        }
        index.sync(chapters: sources)

        let rawHits = index.search(
            query: query,
            bookId: books.count == 1 ? books[0].bookId : nil,
            maxResults: maxTotalHits * 2
        )
        if let onlyChapterId {
            return Array(rawHits.filter { $0.record.chapterId == onlyChapterId }.prefix(maxTotalHits))
        }
        return Array(rawHits.prefix(maxTotalHits))
    }
}

enum BookContentSearchService {
    static func search(
        query: String,
        books: [BookManifest],
        rootDirectory: URL,
        onlyChapterId: String? = nil,
        maxTotalHits: Int = 250,
        maxHitsPerChapter: Int = 40
    ) async -> BookSearchResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return BookSearchResult(matchedBooks: [], hits: [], truncated: false)
        }

        let keywords = trimmed
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        guard !keywords.isEmpty else {
            return BookSearchResult(matchedBooks: [], hits: [], truncated: false)
        }

        var matchedBooks: [BookManifest] = []
        if onlyChapterId == nil && books.count > 1 {
            for book in books {
                let matchTitle = keywords.allSatisfy { book.title.localizedCaseInsensitiveContains($0) }
                let matchAuthor = keywords.allSatisfy { book.author.localizedCaseInsensitiveContains($0) }
                if matchTitle || matchAuthor {
                    matchedBooks.append(book)
                }
            }
        }

        let indexedHits = await SearchIndexCoordinator.shared.search(
            query: trimmed,
            books: books,
            rootDirectory: rootDirectory,
            onlyChapterId: onlyChapterId,
            maxTotalHits: maxTotalHits + 1
        )
        guard !Task.isCancelled else {
            return BookSearchResult(matchedBooks: [], hits: [], truncated: false)
        }

        let bookMap = Dictionary(books.map { ($0.bookId, $0) }, uniquingKeysWith: { first, _ in first })
        var chapterCounts: [String: Int] = [:]
        var hits: [BookSearchHit] = []
        var truncated = indexedHits.count > maxTotalHits

        for item in indexedHits {
            let rec = item.record
            let chKey = "\(rec.bookId)#\(rec.chapterId)"
            let curCount = chapterCounts[chKey, default: 0]
            if curCount >= maxHitsPerChapter {
                continue
            }
            chapterCounts[chKey] = curCount + 1

            let book = bookMap[rec.bookId]
            hits.append(BookSearchHit(
                id: "\(rec.bookId)_\(rec.chapterId)_\(rec.sentenceId)",
                bookId: rec.bookId,
                bookTitle: book?.title ?? rec.bookTitle,
                bookAuthor: book?.author ?? "",
                chapterId: rec.chapterId,
                chapterTitle: rec.chapterTitle,
                paragraphId: rec.paragraphId,
                sentenceId: rec.sentenceId,
                audioStartMs: rec.startMs,
                snippet: item.snippet
            ))
            if hits.count >= maxTotalHits {
                truncated = true
                break
            }
        }

        return BookSearchResult(
            matchedBooks: matchedBooks,
            hits: hits,
            truncated: truncated
        )
    }

    static func highlightedSnippet(
        _ text: String,
        query: String,
        baseColor: Color = .primary,
        highlightColor: Color = BrandPalette.clownfishOrange
    ) -> AttributedString {
        var attributed = AttributedString(text)
        attributed.foregroundColor = baseColor

        let keywords = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }

        for kw in keywords {
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let range = text.range(of: kw, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
                if let attrLower = AttributedString.Index(range.lowerBound, within: attributed),
                   let attrUpper = AttributedString.Index(range.upperBound, within: attributed) {
                    attributed[attrLower..<attrUpper].foregroundColor = highlightColor
                    attributed[attrLower..<attrUpper].font = .subheadline.weight(.bold)
                }
                searchStart = range.upperBound
            }
        }
        return attributed
    }
}
