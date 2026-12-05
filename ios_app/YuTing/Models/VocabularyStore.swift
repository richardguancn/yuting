import Foundation

struct SavedCharacter: Codable, Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let character: String
    let pinyin: String
    let allPinyins: [String]
    let contextSentence: String
    let bookId: String
    let bookTitle: String
    let chapterId: String
    let audioStartMs: Int
    var isMastered: Bool
    let createdAt: Date
    var updatedAt: Date
}

@MainActor
final class VocabularyStore: ObservableObject {
    @Published private(set) var items: [SavedCharacter] = []

    private let fileURL: URL

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dataDir = docs.appendingPathComponent("YuTingData", isDirectory: true)
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        self.fileURL = dataDir.appendingPathComponent("vocabulary.json")
        load()
    }

    var unmasteredCount: Int {
        items.reduce(into: 0) { count, item in
            if !item.isMastered { count += 1 }
        }
    }

    func contains(character: String, pinyin: String) -> Bool {
        item(character: character, pinyin: pinyin) != nil
    }

    func item(character: String, pinyin: String) -> SavedCharacter? {
        items.first { $0.character == character && $0.pinyin == pinyin }
    }

    @discardableResult
    func toggleSave(
        character: String,
        pinyin: String,
        allPinyins: [String],
        contextSentence: String,
        bookId: String,
        bookTitle: String,
        chapterId: String,
        audioStartMs: Int
    ) -> Bool {
        if let idx = items.firstIndex(where: { $0.character == character && $0.pinyin == pinyin }) {
            items.remove(at: idx)
            save()
            return false
        }

        let now = Date()
        let entry = SavedCharacter(
            id: UUID(),
            character: character,
            pinyin: pinyin,
            allPinyins: allPinyins,
            contextSentence: contextSentence,
            bookId: bookId,
            bookTitle: bookTitle,
            chapterId: chapterId,
            audioStartMs: audioStartMs,
            isMastered: false,
            createdAt: now,
            updatedAt: now
        )
        items.insert(entry, at: 0)
        save()
        return true
    }

    func toggleMastered(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].isMastered.toggle()
        items[idx].updatedAt = Date()
        save()
    }

    func delete(id: UUID) {
        items.removeAll { $0.id == id }
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([SavedCharacter].self, from: data) {
            self.items = decoded.sorted { $0.createdAt > $1.createdAt }
        }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted]
        if let data = try? encoder.encode(items) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
