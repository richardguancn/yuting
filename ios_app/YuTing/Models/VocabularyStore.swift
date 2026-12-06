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

    private let fileStore = JSONFileStore<[SavedCharacter]>(fileName: "vocabulary.json", debounceSeconds: 0.2)
    private var lookupByKey: [String: SavedCharacter] = [:]

    init() {
        if let decoded = fileStore.loadSync() {
            let sorted = decoded.sorted { $0.createdAt > $1.createdAt }
            self.items = sorted
            rebuildIndex()
        }
    }

    var unmasteredCount: Int {
        items.reduce(into: 0) { count, item in
            if !item.isMastered { count += 1 }
        }
    }

    func contains(character: String, pinyin: String) -> Bool {
        lookupByKey[Self.makeKey(character: character, pinyin: pinyin)] != nil
    }

    func item(character: String, pinyin: String) -> SavedCharacter? {
        lookupByKey[Self.makeKey(character: character, pinyin: pinyin)]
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
        let key = Self.makeKey(character: character, pinyin: pinyin)
        if let existing = lookupByKey[key] {
            items.removeAll { $0.id == existing.id }
            lookupByKey.removeValue(forKey: key)
            fileStore.scheduleSave(items)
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
        lookupByKey[key] = entry
        fileStore.scheduleSave(items)
        return true
    }

    func toggleMastered(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].isMastered.toggle()
        items[idx].updatedAt = Date()
        lookupByKey[Self.makeKey(character: items[idx].character, pinyin: items[idx].pinyin)] = items[idx]
        fileStore.scheduleSave(items)
    }

    func delete(id: UUID) {
        if let removed = items.first(where: { $0.id == id }) {
            items.removeAll { $0.id == id }
            lookupByKey.removeValue(forKey: Self.makeKey(character: removed.character, pinyin: removed.pinyin))
            fileStore.scheduleSave(items)
        }
    }

    func flush() {
        fileStore.flushSync(items)
    }

    private func rebuildIndex() {
        lookupByKey.removeAll(keepingCapacity: true)
        for item in items {
            lookupByKey[Self.makeKey(character: item.character, pinyin: item.pinyin)] = item
        }
    }

    private static func makeKey(character: String, pinyin: String) -> String {
        "\(character)\u{001F}\(pinyin)"
    }
}
