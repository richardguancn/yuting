import Foundation

enum BookPackageError: LocalizedError {
    case noDownloadedChapters
    case invalidMagicHeader
    case unsupportedVersion(UInt8)
    case unsafeRelativePath(String)
    case missingManifest
    case corruptedArchive

    var errorDescription: String? {
        switch self {
        case .noDownloadedChapters:
            return String(localized: "当前没有可打包的已离线章节。")
        case .invalidMagicHeader:
            return String(localized: "不是有效的「鱼听」离线书籍包（.yutingbook）。")
        case .unsupportedVersion(let ver):
            return String(localized: "离线包版本过新（v\(ver)），请升级「鱼听」后再导入。")
        case .unsafeRelativePath(let path):
            return String(localized: "离线包内包含不安全路径：\(path)")
        case .missingManifest:
            return String(localized: "离线包缺少有效的 book.json 书籍清单。")
        case .corruptedArchive:
            return String(localized: "离线包文件已损坏或不完整。")
        }
    }
}

private struct ArchiveImageOnlyAlignment: Decodable {
    struct Paragraph: Decodable {
        let imageFile: String?
        enum CodingKeys: String, CodingKey {
            case imageFile = "image_file"
        }
    }
    let paragraphs: [Paragraph]
    var imageFiles: Set<String> { Set(paragraphs.compactMap(\.imageFile)) }
}

/// 纯 Swift 流式二进制打包/解包器，用于将整本书及音频打包为 `.yutingbook` 离线文件（零内存峰值压力）。
enum BookPackageArchiver {
    static func collectExportEntries(
        book: BookManifest,
        chapterIds: Set<String>?,
        bookDirectory: URL
    ) throws -> [(relativePath: String, url: URL, size: UInt64)] {
        let fm = FileManager.default
        var rawEntries: [ArchiveEntryDescriptor] = []

        let manifestURL = bookDirectory.appendingPathComponent("book.json")
        guard fm.fileExists(atPath: manifestURL.path) else {
            throw BookPackageError.missingManifest
        }
        rawEntries.append(ArchiveEntryDescriptor(relativePath: "book.json", url: manifestURL, size: fileSize(at: manifestURL)))

        if let cover = book.coverImage, !cover.isEmpty {
            guard YuTingPathSafety.isSafeRelativePath(cover) else {
                throw BookPackageError.unsafeRelativePath(cover)
            }
            let coverURL = bookDirectory.appendingPathComponent(cover)
            if fm.fileExists(atPath: coverURL.path) {
                rawEntries.append(ArchiveEntryDescriptor(relativePath: cover, url: coverURL, size: fileSize(at: coverURL)))
            }
        }

        var chapterCount = 0
        var illustrations = Set<String>()
        var seenAlignments = Set<String>()
        let decoder = JSONDecoder()

        for chapter in book.chapters + (book.voiceVersions ?? []).flatMap(\.chapters) {
            if let chapterIds, !chapterIds.contains(chapter.id) { continue }
            guard YuTingPathSafety.isSafeRelativePath(chapter.alignmentFile) else {
                throw BookPackageError.unsafeRelativePath(chapter.alignmentFile)
            }
            let alignURL = bookDirectory.appendingPathComponent(chapter.alignmentFile)
            guard fm.fileExists(atPath: alignURL.path) else { continue }

            chapterCount += 1
            rawEntries.append(ArchiveEntryDescriptor(relativePath: chapter.alignmentFile, url: alignURL, size: fileSize(at: alignURL)))
            if chapter.durationMs > 0 {
                guard YuTingPathSafety.isSafeRelativePath(chapter.audioFile) else {
                    throw BookPackageError.unsafeRelativePath(chapter.audioFile)
                }
                let audioURL = bookDirectory.appendingPathComponent(chapter.audioFile)
                if fm.fileExists(atPath: audioURL.path) {
                    rawEntries.append(ArchiveEntryDescriptor(relativePath: chapter.audioFile, url: audioURL, size: fileSize(at: audioURL)))
                }
            }
            if seenAlignments.insert(chapter.alignmentFile).inserted {
                let alignment = try decoder.decode(ArchiveImageOnlyAlignment.self, from: Data(contentsOf: alignURL))
                illustrations.formUnion(alignment.imageFiles)
            }
        }

        if chapterCount == 0 {
            throw BookPackageError.noDownloadedChapters
        }
        for path in illustrations.sorted() {
            guard ChapterAlignment.isImageFile(path) else { throw BookPackageError.unsafeRelativePath(path) }
            let image = bookDirectory.appendingPathComponent(path)
            guard fm.fileExists(atPath: image.path) else { throw BookPackageError.corruptedArchive }
            rawEntries.append(ArchiveEntryDescriptor(relativePath: path, url: image, size: fileSize(at: image)))
        }

        let unique = try mapCodecError {
            try BookArchiveCodec.deduplicateAndValidateEntries(rawEntries)
        }
        return unique.map { ($0.relativePath, $0.url, $0.size) }
    }

    static func collectExportEntriesAsync(
        book: BookManifest,
        chapterIds: Set<String>?,
        bookDirectory: URL
    ) async throws -> [(relativePath: String, url: URL, size: UInt64)] {
        try await Task.detached(priority: .userInitiated) {
            try collectExportEntries(book: book, chapterIds: chapterIds, bookDirectory: bookDirectory)
        }.value
    }

    static func exportPackage(
        book: BookManifest,
        chapterIds: Set<String>?,
        bookDirectory: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let entries = try collectExportEntries(book: book, chapterIds: chapterIds, bookDirectory: bookDirectory)
            let fm = FileManager.default
            let exportDir = fm.temporaryDirectory.appendingPathComponent("YuTingExport", isDirectory: true)
            try? fm.createDirectory(at: exportDir, withIntermediateDirectories: true)

            let safeTitle = YuTingPathSafety.sanitizeFilename(book.title, fallback: "yuting_book")
            let outURL = exportDir.appendingPathComponent("\(safeTitle).yutingbook")
            let descriptors = entries.map { ArchiveEntryDescriptor(relativePath: $0.relativePath, url: $0.url, size: $0.size) }
            try mapCodecError {
                try BookArchiveCodec.writeArchive(entries: descriptors, to: outURL, progress: progress)
            }
            return outURL
        }.value
    }

    static func importPackage(
        from sourceURL: URL,
        rootDirectory: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> BookManifest {
        try await Task.detached(priority: .userInitiated) {
            let accessing = sourceURL.startAccessingSecurityScopedResource()
            defer {
                if accessing { sourceURL.stopAccessingSecurityScopedResource() }
            }

            let fm = FileManager.default
            let totalSize = max(UInt64(1), fileSize(at: sourceURL))
            let stagingDir = fm.temporaryDirectory.appendingPathComponent("YuTingImport_\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: stagingDir) }

            try mapCodecError {
                try BookArchiveCodec.extractArchive(
                    from: sourceURL,
                    to: stagingDir,
                    totalArchiveBytes: totalSize,
                    progress: progress
                )
            }

            let manifestURL = stagingDir.appendingPathComponent("book.json")
            guard fm.fileExists(atPath: manifestURL.path),
                  let manifestData = try? Data(contentsOf: manifestURL),
                  let manifest = try? JSONDecoder().decode(BookManifest.self, from: manifestData) else {
                throw BookPackageError.missingManifest
            }

            guard YuTingPathSafety.isValidBookId(manifest.bookId) else {
                throw BookPackageError.unsafeRelativePath(manifest.bookId)
            }
            let destBookDir = rootDirectory.appendingPathComponent(manifest.bookId, isDirectory: true)
            guard YuTingPathSafety.isDescendant(destBookDir, ofRoot: rootDirectory) else {
                throw BookPackageError.unsafeRelativePath(manifest.bookId)
            }
            try mergeDirectory(from: stagingDir, to: destBookDir, moveFromStaging: true)
            progress(1.0)
            return manifest
        }.value
    }

    static func mergeDirectory(from sourceDir: URL, to destDir: URL, moveFromStaging: Bool = false) throws {
        let fm = FileManager.default
        let manifestURL = destDir.appendingPathComponent("book.json")
        let existing = (try? Data(contentsOf: manifestURL)).flatMap { try? JSONDecoder().decode(BookManifest.self, from: $0) }
        let manifestData = try Data(contentsOf: sourceDir.appendingPathComponent("book.json"))
        var manifest = try JSONDecoder().decode(BookManifest.self, from: manifestData)
        guard YuTingPathSafety.isValidBookId(manifest.bookId) else {
            throw BookPackageError.unsafeRelativePath(manifest.bookId)
        }
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        guard let enumerator = fm.enumerator(
            at: sourceDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let baseResolved = sourceDir.resolvingSymlinksInPath().standardizedFileURL.path
        let basePrefix = baseResolved.hasSuffix("/") ? baseResolved : baseResolved + "/"
        while let itemURL = enumerator.nextObject() as? URL {
            let values = try itemURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                throw BookPackageError.unsafeRelativePath(itemURL.lastPathComponent)
            }
            let itemPath = itemURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard itemPath.hasPrefix(basePrefix) else { continue }
            let rel = String(itemPath.dropFirst(basePrefix.count))
            guard rel != "book.json", YuTingPathSafety.isSafeRelativePath(rel) else { continue }

            let targetURL = destDir.appendingPathComponent(rel, isDirectory: values.isDirectory ?? false)
            guard YuTingPathSafety.isDescendant(targetURL, ofRoot: destDir) else {
                throw BookPackageError.unsafeRelativePath(rel)
            }

            if values.isDirectory == true {
                try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
            } else {
                try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: targetURL.path) {
                    try fm.removeItem(at: targetURL)
                }
                if moveFromStaging {
                    // 优先同卷 O(1) rename，跨卷时回退 copyItem
                    if (try? fm.moveItem(at: itemURL, to: targetURL)) == nil {
                        try fm.copyItem(at: itemURL, to: targetURL)
                    }
                } else {
                    try fm.copyItem(at: itemURL, to: targetURL)
                }
            }
        }

        if let existing, existing.voiceVersions?.isEmpty == false {
            manifest.preserveVoiceVersions(from: existing)
            try JSONEncoder().encode(manifest).write(to: manifestURL, options: .atomic)
        } else {
            try manifestData.write(to: manifestURL, options: .atomic)
        }
    }

    static func isSafeRelativePath(_ path: String) -> Bool {
        YuTingPathSafety.isSafeRelativePath(path)
    }

    private static func mapCodecError<T>(_ block: () throws -> T) throws -> T {
        do {
            return try block()
        } catch let err as BookArchiveCodecError {
            switch err {
            case .invalidMagicHeader:
                throw BookPackageError.invalidMagicHeader
            case .unsupportedVersion(let v):
                throw BookPackageError.unsupportedVersion(v)
            case .unsafeRelativePath(let p), .invalidBookId(let p), .duplicateRelativePath(let p):
                throw BookPackageError.unsafeRelativePath(p)
            default:
                throw BookPackageError.corruptedArchive
            }
        }
    }

    private static func fileSize(at url: URL) -> UInt64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
    }
}
