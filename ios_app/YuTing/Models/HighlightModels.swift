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
        case .coral: return "珊瑚橙"
        case .amber: return "琥珀黄"
        case .teal: return "深海青"
        case .sage: return "薄荷绿"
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

struct BookHighlight: Codable, Identifiable, Equatable, Hashable, Sendable {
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

    private let fileURL: URL

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dataDir = docs.appendingPathComponent("YuTingData", isDirectory: true)
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        self.fileURL = dataDir.appendingPathComponent("highlights.json")
        load()
    }

    func highlights(for bookId: String) -> [BookHighlight] {
        highlights.filter { $0.bookId == bookId }
    }

    func highlights(bookId: String, chapterId: String, paragraphId: String) -> [BookHighlight] {
        highlights.filter {
            $0.bookId == bookId && $0.chapterId == chapterId && $0.paragraphId == paragraphId
        }
    }

    func highlightCount(for bookId: String) -> Int {
        highlights.reduce(into: 0) { count, item in
            if item.bookId == bookId { count += 1 }
        }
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
        let cleanedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedNote = (cleanedNote?.isEmpty == false) ? cleanedNote : nil

        // 若同一段落、同一字符范围已存在划线，直接更新颜色与备注避免重复
        if let existingIdx = highlights.firstIndex(where: {
            $0.bookId == book.bookId
                && $0.chapterId == chapter.id
                && $0.paragraphId == paragraphId
                && $0.charStart == charStart
                && $0.charEnd == charEnd
        }) {
            var updated = highlights[existingIdx]
            updated.color = color
            if let normalizedNote {
                updated.note = normalizedNote
            }
            updated.updatedAt = now
            highlights[existingIdx] = updated
            save()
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
            charStart: max(0, charStart),
            charEnd: max(charStart + 1, charEnd),
            quoteText: quoteText,
            note: normalizedNote,
            color: color,
            audioStartMs: max(0, audioStartMs),
            createdAt: now,
            updatedAt: now
        )
        highlights.insert(item, at: 0)
        save()
        return item
    }

    func updateColor(id: UUID, color: HighlightColor) {
        guard let idx = highlights.firstIndex(where: { $0.id == id }) else { return }
        highlights[idx].color = color
        highlights[idx].updatedAt = Date()
        save()
    }

    func updateNote(id: UUID, note: String?) {
        guard let idx = highlights.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        highlights[idx].note = (trimmed?.isEmpty == false) ? trimmed : nil
        highlights[idx].updatedAt = Date()
        save()
    }

    func delete(id: UUID) {
        let oldCount = highlights.count
        highlights.removeAll { $0.id == id }
        if highlights.count != oldCount {
            save()
        }
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            highlights = []
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([BookHighlight].self, from: data) {
            highlights = decoded.sorted { $0.createdAt > $1.createdAt }
        }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(highlights) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
