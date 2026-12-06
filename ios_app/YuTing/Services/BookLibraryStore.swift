import Foundation
import ImageIO
import UIKit

@MainActor
final class BookLibraryStore: ObservableObject {
    @Published private(set) var books: [BookManifest] = []
    @Published var errorMessage: String?

    let rootDirectory: URL
    private let coverCache = NSCache<NSString, UIImage>()
    private let illustrationCache = NSCache<NSString, UIImage>()
    private var existingFilesByBook: [String: Set<String>] = [:]
    private var chapterCountCache: [String: (downloaded: Int, readable: Int)] = [:]

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.rootDirectory = docs.appendingPathComponent("Audiobooks", isDirectory: true)
        coverCache.countLimit = 120
        coverCache.totalCostLimit = 32 * 1024 * 1024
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
        existingFilesByBook.removeAll()
        chapterCountCache.removeAll()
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

    /// 增量刷新单本书：避免同步单书后清空全部书籍封面与插图缓存。
    func reloadBook(_ bookId: String) {
        guard YuTingPathSafety.isValidBookId(bookId) else {
            reload()
            return
        }
        existingFilesByBook.removeValue(forKey: bookId)
        chapterCountCache.removeValue(forKey: bookId)
        if let existing = books.first(where: { $0.bookId == bookId }), let cover = existing.coverImage {
            coverCache.removeObject(forKey: "\(bookId)/\(cover)" as NSString)
        }

        let dir = bookDirectory(for: bookId)
        let manifestURL = dir.appendingPathComponent("book.json")
        var updated = books.filter { $0.bookId != bookId }
        if let data = try? Data(contentsOf: manifestURL),
           let manifest = try? JSONDecoder().decode(BookManifest.self, from: data) {
            updated.append(manifest)
        }
        books = updated.sorted { $0.title.localizedCompare($1.title) == .orderedAscending }
    }

    private func normalizedRelativePath(_ path: String) -> String {
        path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private func cachedFiles(for bookId: String) -> Set<String> {
        if let cached = existingFilesByBook[bookId] {
            return cached
        }
        let dir = bookDirectory(for: bookId)
        var collected: Set<String> = []
        if let enumerator = FileManager.default.enumerator(atPath: dir.path) {
            while let rel = enumerator.nextObject() as? String {
                if rel.split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
                    continue
                }
                collected.insert(rel)
            }
        }
        existingFilesByBook[bookId] = collected
        return collected
    }

    func isChapterDownloaded(bookId: String, chapter: ChapterMeta) -> Bool {
        guard chapter.durationMs > 0 else { return false }
        let files = cachedFiles(for: bookId)
        return files.contains(normalizedRelativePath(chapter.audioFile))
            && files.contains(normalizedRelativePath(chapter.alignmentFile))
    }

    func isChapterReadable(bookId: String, chapter: ChapterMeta) -> Bool {
        cachedFiles(for: bookId).contains(normalizedRelativePath(chapter.alignmentFile))
    }

    private func chapterCounts(for book: BookManifest) -> (downloaded: Int, readable: Int) {
        if let cached = chapterCountCache[book.bookId] {
            return cached
        }
        let files = cachedFiles(for: book.bookId)
        var downloaded = 0
        var readable = 0
        for chapter in book.chapters {
            let align = normalizedRelativePath(chapter.alignmentFile)
            let hasAlign = files.contains(align)
            if hasAlign {
                readable += 1
                if chapter.durationMs > 0 && files.contains(normalizedRelativePath(chapter.audioFile)) {
                    downloaded += 1
                }
            }
        }
        let counts = (downloaded: downloaded, readable: readable)
        chapterCountCache[book.bookId] = counts
        return counts
    }

    func downloadedChapterCount(for book: BookManifest) -> Int {
        chapterCounts(for: book).downloaded
    }

    func readableChapterCount(for book: BookManifest) -> Int {
        chapterCounts(for: book).readable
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

    nonisolated func loadAlignmentAsync(bookId: String, alignmentFile: String) async -> ChapterAlignment? {
        let root = await MainActor.run { self.rootDirectory }
        return await Task.detached(priority: .userInitiated) {
            let url = root.appendingPathComponent(bookId, isDirectory: true).appendingPathComponent(alignmentFile)
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(ChapterAlignment.self, from: data)
        }.value
    }

    func cachedCoverImage(for book: BookManifest) -> UIImage? {
        guard let cover = book.coverImage else { return nil }
        return coverCache.object(forKey: "\(book.bookId)/\(cover)" as NSString)
    }

    func coverImage(for book: BookManifest) -> UIImage? {
        guard let cover = book.coverImage, YuTingPathSafety.isSafeRelativePath(cover) else { return nil }
        let key = "\(book.bookId)/\(cover)" as NSString
        if let cached = coverCache.object(forKey: key) {
            return cached
        }
        let url = bookDirectory(for: book.bookId).appendingPathComponent(cover)
        guard let img = UIImage(contentsOfFile: url.path) else { return nil }
        let cost = img.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        coverCache.setObject(img, forKey: key, cost: cost)
        return img
    }

    func loadCoverThumbnailAsync(for book: BookManifest, maxPixelSize: Int = 360) async -> UIImage? {
        guard let cover = book.coverImage, YuTingPathSafety.isSafeRelativePath(cover) else { return nil }
        let key = "\(book.bookId)/\(cover)#\(maxPixelSize)" as NSString
        if let hit = coverCache.object(forKey: key) {
            return hit
        }
        let url = bookDirectory(for: book.bookId).appendingPathComponent(cover)
        let img = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            let options: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cgImage = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else {
                return nil
            }
            return UIImage(cgImage: cgImage)
        }.value
        if let img {
            let cost = img.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
            coverCache.setObject(img, forKey: key, cost: cost)
        }
        return img
    }

    func illustrationExists(bookId: String, file: String) -> Bool {
        guard ChapterAlignment.isImageFile(file) else { return false }
        return FileManager.default.fileExists(atPath: bookDirectory(for: bookId).appendingPathComponent(file).path)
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
        existingFilesByBook.removeValue(forKey: book.bookId)
        chapterCountCache.removeValue(forKey: book.bookId)
        let dir = bookDirectory(for: book.bookId)
        try? FileManager.default.removeItem(at: dir)
        reloadBook(book.bookId)
    }

    /// 支持从 iOS「文件」App 导入通过 AirDrop 传输过来的整本有声书文件夹（带严格路径穿越与符号链接校验）。
    func importFolder(from securityScopedURL: URL) {
        let accessing = securityScopedURL.startAccessingSecurityScopedResource()
        defer {
            if accessing { securityScopedURL.stopAccessingSecurityScopedResource() }
        }

        let manifestCandidate = securityScopedURL.appendingPathComponent("book.json")
        guard FileManager.default.fileExists(atPath: manifestCandidate.path),
              let data = try? Data(contentsOf: manifestCandidate),
              let manifest = try? JSONDecoder().decode(BookManifest.self, from: data) else {
            errorMessage = String(localized: "所选文件夹中未找到有效的 book.json，请选择有声书目录。")
            return
        }

        guard YuTingPathSafety.isValidBookId(manifest.bookId) else {
            errorMessage = String(localized: "无效的书籍目录标识：\(manifest.bookId)")
            return
        }

        let dest = bookDirectory(for: manifest.bookId)
        guard YuTingPathSafety.isDescendant(dest, ofRoot: rootDirectory) else {
            errorMessage = String(localized: "不安全的目标书籍路径：\(manifest.bookId)")
            return
        }

        do {
            try BookPackageArchiver.mergeDirectory(from: securityScopedURL, to: dest)
            reloadBook(manifest.bookId)
        } catch {
            errorMessage = String(localized: "导入失败：\(error.localizedDescription)")
        }
    }

    /// 统一处理通过「文件」App / AirDrop 打开的 `.yutingbook` 离线包导入。
    func importPackageFile(from url: URL) async -> BookManifest? {
        do {
            let manifest = try await BookPackageArchiver.importPackage(
                from: url,
                rootDirectory: rootDirectory,
                progress: { _ in }
            )
            reloadBook(manifest.bookId)
            return manifest
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }
}
