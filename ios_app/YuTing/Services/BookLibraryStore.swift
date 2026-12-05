import Foundation
import UIKit

@MainActor
final class BookLibraryStore: ObservableObject {
    @Published private(set) var books: [BookManifest] = []
    @Published var errorMessage: String?

    let rootDirectory: URL
    private let coverCache = NSCache<NSString, UIImage>()
    private let illustrationCache = NSCache<NSString, UIImage>()

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.rootDirectory = docs.appendingPathComponent("Audiobooks", isDirectory: true)
        illustrationCache.totalCostLimit = 48 * 1024 * 1024
        try? FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        reload()
    }

    func bookDirectory(for bookId: String) -> URL {
        rootDirectory.appendingPathComponent(bookId, isDirectory: true)
    }

    func reload() {
        coverCache.removeAllObjects()
        illustrationCache.removeAllObjects()
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            books = []
            return
        }

        var loaded: [BookManifest] = []
        let decoder = JSONDecoder()
        for dir in items {
            let manifestURL = dir.appendingPathComponent("book.json")
            guard FileManager.default.fileExists(atPath: manifestURL.path),
                  let data = try? Data(contentsOf: manifestURL),
                  let manifest = try? decoder.decode(BookManifest.self, from: data) else {
                continue
            }
            loaded.append(manifest)
        }
        books = loaded.sorted { $0.title.localizedCompare($1.title) == .orderedAscending }
    }

    func isChapterDownloaded(bookId: String, chapter: ChapterMeta) -> Bool {
        let dir = bookDirectory(for: bookId)
        let audio = dir.appendingPathComponent(chapter.audioFile)
        let align = dir.appendingPathComponent(chapter.alignmentFile)
        return FileManager.default.fileExists(atPath: audio.path)
            && FileManager.default.fileExists(atPath: align.path)
            && chapter.durationMs > 0
    }

    func isChapterReadable(bookId: String, chapter: ChapterMeta) -> Bool {
        FileManager.default.fileExists(atPath: bookDirectory(for: bookId).appendingPathComponent(chapter.alignmentFile).path)
    }

    func downloadedChapterCount(for book: BookManifest) -> Int {
        book.chapters.filter { isChapterDownloaded(bookId: book.bookId, chapter: $0) }.count
    }

    func readableChapterCount(for book: BookManifest) -> Int {
        book.chapters.filter { isChapterReadable(bookId: book.bookId, chapter: $0) }.count
    }

    func downloadedVoiceVersions(for book: BookManifest) -> [BookVoiceVersion] {
        (book.voiceVersions ?? []).filter { version in
            version.chapters.contains { isChapterDownloaded(bookId: book.bookId, chapter: $0) }
        }
    }

    func audioURL(bookId: String, chapter: ChapterMeta) -> URL {
        bookDirectory(for: bookId).appendingPathComponent(chapter.audioFile)
    }

    func loadAlignment(bookId: String, chapter: ChapterMeta) -> ChapterAlignment? {
        let url = bookDirectory(for: bookId).appendingPathComponent(chapter.alignmentFile)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ChapterAlignment.self, from: data)
    }

    func coverImage(for book: BookManifest) -> UIImage? {
        guard let cover = book.coverImage else { return nil }
        let key = "\(book.bookId)/\(cover)" as NSString
        if let cached = coverCache.object(forKey: key) {
            return cached
        }
        let url = bookDirectory(for: book.bookId).appendingPathComponent(cover)
        guard let img = UIImage(contentsOfFile: url.path) else { return nil }
        coverCache.setObject(img, forKey: key)
        return img
    }

    func illustration(bookId: String, file: String) -> UIImage? {
        guard ChapterAlignment.isImageFile(file) else { return nil }
        let url = bookDirectory(for: bookId).appendingPathComponent(file)
        let key = url.path as NSString
        if let cached = illustrationCache.object(forKey: key) { return cached }
        guard let image = UIImage(contentsOfFile: url.path) else { return nil }
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        illustrationCache.setObject(image, forKey: key, cost: cost)
        return image
    }

    func deleteBook(_ book: BookManifest) {
        if let cover = book.coverImage {
            coverCache.removeObject(forKey: "\(book.bookId)/\(cover)" as NSString)
        }
        let dir = bookDirectory(for: book.bookId)
        try? FileManager.default.removeItem(at: dir)
        reload()
    }

    /// 支持从 iOS「文件」App 导入通过 AirDrop 传输过来的整本有声书文件夹。
    func importFolder(from securityScopedURL: URL) {
        let accessing = securityScopedURL.startAccessingSecurityScopedResource()
        defer {
            if accessing { securityScopedURL.stopAccessingSecurityScopedResource() }
        }

        let manifestCandidate = securityScopedURL.appendingPathComponent("book.json")
        guard FileManager.default.fileExists(atPath: manifestCandidate.path),
              let data = try? Data(contentsOf: manifestCandidate),
              let manifest = try? JSONDecoder().decode(BookManifest.self, from: data) else {
            errorMessage = "所选文件夹中未找到有效的 book.json，请选择有声书目录。"
            return
        }

        let dest = bookDirectory(for: manifest.bookId)
        do {
            try BookPackageArchiver.mergeDirectory(from: securityScopedURL, to: dest)
            reload()
        } catch {
            errorMessage = "导入失败：\(error.localizedDescription)"
        }
    }
}
