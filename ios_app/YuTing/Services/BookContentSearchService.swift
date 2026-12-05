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

        return await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let decoder = JSONDecoder()

            var matchedBooks: [BookManifest] = []
            if onlyChapterId == nil && books.count > 1 {
                for book in books {
                    if Task.isCancelled { break }
                    let matchTitle = keywords.allSatisfy { book.title.localizedCaseInsensitiveContains($0) }
                    let matchAuthor = keywords.allSatisfy { book.author.localizedCaseInsensitiveContains($0) }
                    if matchTitle || matchAuthor {
                        matchedBooks.append(book)
                    }
                }
            }

            var hits: [BookSearchHit] = []
            var truncated = false

            outer: for book in books {
                if Task.isCancelled { break }
                let bookDir = rootDirectory.appendingPathComponent(book.bookId, isDirectory: true)

                for chapter in book.chapters {
                    if Task.isCancelled { break outer }
                    if let onlyChapterId, chapter.id != onlyChapterId {
                        continue
                    }

                    let alignURL = bookDir.appendingPathComponent(chapter.alignmentFile)
                    guard fm.fileExists(atPath: alignURL.path),
                          let data = try? Data(contentsOf: alignURL),
                          let alignment = try? decoder.decode(ChapterAlignment.self, from: data) else {
                        continue
                    }

                    var chapterHits = 0
                    for paragraph in alignment.paragraphs {
                        if Task.isCancelled { break outer }
                        for sentence in paragraph.sentences {
                            let text = sentence.displayText
                            guard keywords.allSatisfy({ text.localizedCaseInsensitiveContains($0) }) else {
                                continue
                            }

                            let snippet = makeSnippet(from: text, keywords: keywords, contextRadius: 36)
                            let hit = BookSearchHit(
                                id: "\(book.bookId)_\(chapter.id)_\(sentence.id)",
                                bookId: book.bookId,
                                bookTitle: book.title,
                                bookAuthor: book.author,
                                chapterId: chapter.id,
                                chapterTitle: chapter.title,
                                paragraphId: paragraph.id,
                                sentenceId: sentence.id,
                                audioStartMs: sentence.startMs,
                                snippet: snippet
                            )
                            hits.append(hit)
                            chapterHits += 1

                            if hits.count >= maxTotalHits {
                                truncated = true
                                break outer
                            }
                            if chapterHits >= maxHitsPerChapter {
                                break
                            }
                        }
                        if chapterHits >= maxHitsPerChapter {
                            break
                        }
                    }
                }
            }

            return BookSearchResult(
                matchedBooks: matchedBooks,
                hits: hits,
                truncated: truncated
            )
        }.value
    }

    private static func makeSnippet(from text: String, keywords: [String], contextRadius: Int) -> String {
        guard text.count > contextRadius * 2 + 12 else { return text }

        let anchorRange = keywords
            .compactMap { text.range(of: $0, options: [.caseInsensitive]) }
            .min { $0.lowerBound < $1.lowerBound }

        guard let anchorRange else {
            let endIdx = text.index(text.startIndex, offsetBy: min(text.count, contextRadius * 2))
            return String(text[..<endIdx]) + "…"
        }

        let startOffset = text.distance(from: text.startIndex, to: anchorRange.lowerBound)
        let beginOffset = max(0, startOffset - contextRadius)
        let endOffset = min(text.count, beginOffset + contextRadius * 2 + keywords[0].count)

        let beginIdx = text.index(text.startIndex, offsetBy: beginOffset)
        let endIdx = text.index(text.startIndex, offsetBy: endOffset)

        var result = String(text[beginIdx..<endIdx])
        if beginOffset > 0 {
            result = "…" + result
        }
        if endOffset < text.count {
            result += "…"
        }
        return result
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
