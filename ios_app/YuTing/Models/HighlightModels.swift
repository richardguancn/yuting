import Foundation
import SwiftUI
import UIKit

enum HighlightColor: String, CaseIterable, Codable, Identifiable, Sendable {
    case coral
    case amber
    case teal
    case sage

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .coral: return String(localized: "珊瑚橙")
        case .amber: return String(localized: "琥珀黄")
        case .teal: return String(localized: "深海青")
        case .sage: return String(localized: "薄荷绿")
        }
    }

    var swatchColor: Color {
        switch self {
        case .coral: return BrandPalette.clownfishOrange
        case .amber: return Color(red: 0.90, green: 0.68, blue: 0.14)
        case .teal: return BrandPalette.oceanTeal
        case .sage: return Color(red: 0.18, green: 0.62, blue: 0.45)
        }
    }

    func uiUnderlineColor(for theme: ReaderTheme) -> UIColor {
        switch self {
        case .coral:
            return theme == .night
                ? UIColor(red: 0.96, green: 0.52, blue: 0.30, alpha: 0.92)
                : UIColor(red: 0.91, green: 0.42, blue: 0.20, alpha: 0.88)
        case .amber:
            return theme == .night
                ? UIColor(red: 0.94, green: 0.74, blue: 0.26, alpha: 0.92)
                : UIColor(red: 0.86, green: 0.62, blue: 0.10, alpha: 0.88)
        case .teal:
            return theme == .night
                ? UIColor(red: 0.26, green: 0.68, blue: 0.84, alpha: 0.92)
                : UIColor(red: 0.08, green: 0.42, blue: 0.56, alpha: 0.88)
        case .sage:
            return theme == .night
                ? UIColor(red: 0.30, green: 0.76, blue: 0.58, alpha: 0.92)
                : UIColor(red: 0.16, green: 0.58, blue: 0.42, alpha: 0.88)
        }
    }

    func uiFillColor(for theme: ReaderTheme) -> UIColor {
        let base = uiUnderlineColor(for: theme)
        return base.withAlphaComponent(theme == .night ? 0.18 : 0.13)
    }
}

struct BookHighlight: Codable, Identifiable, Equatable, Hashable, Sendable, IndexedHighlight {
    let id: UUID
    let bookId: String
    let bookTitle: String
    let bookAuthor: String
    let chapterId: String
    let chapterTitle: String
    let paragraphId: String
    let sentenceId: String?
    var charStart: Int
    var charEnd: Int
    var quoteText: String
    var note: String?
    var color: HighlightColor
    var audioStartMs: Int
    let createdAt: Date
    var updatedAt: Date
}

@MainActor
final class HighlightStore: ObservableObject {
    @Published private(set) var highlights: [BookHighlight] = []

    private var index = HighlightLookupIndex<BookHighlight>()
    private let fileStore = JSONFileStore<[BookHighlight]>(fileName: "highlights.json", debounceSeconds: 0.2)

    init() {
        if let decoded = fileStore.loadSync() {
            let sorted = decoded.sorted { $0.createdAt > $1.createdAt }
            self.highlights = sorted
            self.index.rebuild(from: sorted)
        }
    }

    func highlights(for bookId: String) -> [BookHighlight] {
        index.query(bookId: bookId)
    }

    func highlights(bookId: String, chapterId: String) -> [BookHighlight] {
        index.query(bookId: bookId, chapterId: chapterId)
    }

    func highlights(bookId: String, chapterId: String, paragraphId: String) -> [BookHighlight] {
        index.query(bookId: bookId, chapterId: chapterId, paragraphId: paragraphId)
    }

    func highlightCount(for bookId: String) -> Int {
        index.query(bookId: bookId).count
    }

    @discardableResult
    func addHighlight(
        book: BookManifest,
        chapter: ChapterMeta,
        paragraphId: String,
        sentenceId: String?,
        charStart: Int,
        charEnd: Int,
        quoteText: String,
        note: String? = nil,
        color: HighlightColor = .coral,
        audioStartMs: Int
    ) -> BookHighlight {
        let now = Date()
        let normalizedRange = NormalizedHighlightRange(start: charStart, end: charEnd)
        let cleanedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedNote = (cleanedNote?.isEmpty == false) ? cleanedNote : nil

        if let existing = index.containsDuplicate(
            bookId: book.bookId,
            chapterId: chapter.id,
            paragraphId: paragraphId,
            start: normalizedRange.charStart,
            end: normalizedRange.charEnd
        ), let existingIdx = highlights.firstIndex(where: { $0.id == existing.id }) {
            var updated = highlights[existingIdx]
            updated.color = color
            if let normalizedNote {
                updated.note = normalizedNote
            }
            updated.updatedAt = now
            highlights[existingIdx] = updated
            index.rebuild(from: highlights)
            fileStore.scheduleSave(highlights)
            return updated
        }

        let item = BookHighlight(
            id: UUID(),
            bookId: book.bookId,
            bookTitle: book.title,
            bookAuthor: book.author,
            chapterId: chapter.id,
            chapterTitle: chapter.title,
            paragraphId: paragraphId,
            sentenceId: sentenceId,
            charStart: normalizedRange.charStart,
            charEnd: normalizedRange.charEnd,
            quoteText: quoteText,
            note: normalizedNote,
            color: color,
            audioStartMs: max(0, audioStartMs),
            createdAt: now,
            updatedAt: now
        )
        highlights.insert(item, at: 0)
        index.insert(item)
        fileStore.scheduleSave(highlights)
        return item
    }

    func updateColor(id: UUID, color: HighlightColor) {
        guard let idx = highlights.firstIndex(where: { $0.id == id }) else { return }
        highlights[idx].color = color
        highlights[idx].updatedAt = Date()
        index.rebuild(from: highlights)
        fileStore.scheduleSave(highlights)
    }

    func updateNote(id: UUID, note: String?) {
        guard let idx = highlights.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        highlights[idx].note = (trimmed?.isEmpty == false) ? trimmed : nil
        highlights[idx].updatedAt = Date()
        index.rebuild(from: highlights)
        fileStore.scheduleSave(highlights)
    }

    func delete(id: UUID) {
        let oldCount = highlights.count
        highlights.removeAll { $0.id == id }
        if highlights.count != oldCount {
            index.rebuild(from: highlights)
            fileStore.scheduleSave(highlights)
        }
    }

    func flush() {
        fileStore.flushSync(highlights)
    }
}
