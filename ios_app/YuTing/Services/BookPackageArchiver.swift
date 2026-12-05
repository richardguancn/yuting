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
            return "当前没有可打包的已离线章节。"
        case .invalidMagicHeader:
            return "不是有效的「鱼听」离线书籍包（.yutingbook）。"
        case .unsupportedVersion(let ver):
            return "离线包版本过新（v\(ver)），请升级「鱼听」后再导入。"
        case .unsafeRelativePath(let path):
            return "离线包内包含不安全路径：\(path)"
        case .missingManifest:
            return "离线包缺少有效的 book.json 书籍清单。"
        case .corruptedArchive:
            return "离线包文件已损坏或不完整。"
        }
    }
}

/// 纯 Swift 流式二进制打包/解包器，用于将整本书及音频打包为 `.yutingbook` 离线文件（零内存峰值压力）。
/// 文件格式：Magic("YTBK", 4B) + Version(1B) + FileCount(UInt32 LE) + [PathLen(UInt16 LE) + UTF8Path + FileSize(UInt64 LE) + RawBytes]...
enum BookPackageArchiver {
    private static let magicBytes: [UInt8] = [0x59, 0x54, 0x42, 0x4B] // "YTBK"
    private static let formatVersion: UInt8 = 1
    private static let chunkSize = 1024 * 1024

    static func collectExportEntries(
        book: BookManifest,
        chapterIds: Set<String>?,
        bookDirectory: URL
    ) throws -> [(relativePath: String, url: URL, size: UInt64)] {
        let fm = FileManager.default
        var entries: [(String, URL, UInt64)] = []

        let manifestURL = bookDirectory.appendingPathComponent("book.json")
        guard fm.fileExists(atPath: manifestURL.path) else {
            throw BookPackageError.missingManifest
        }
        entries.append(("book.json", manifestURL, fileSize(at: manifestURL)))

        if let cover = book.coverImage, !cover.isEmpty {
            let coverURL = bookDirectory.appendingPathComponent(cover)
            if fm.fileExists(atPath: coverURL.path) {
                entries.append((cover, coverURL, fileSize(at: coverURL)))
            }
        }

        var chapterCount = 0
        var illustrations = Set<String>()
        for chapter in book.chapters + (book.voiceVersions ?? []).flatMap(\.chapters) {
            if let chapterIds, !chapterIds.contains(chapter.id) { continue }
            let audioURL = bookDirectory.appendingPathComponent(chapter.audioFile)
            let alignURL = bookDirectory.appendingPathComponent(chapter.alignmentFile)
            guard fm.fileExists(atPath: alignURL.path) else {
                continue
            }
            chapterCount += 1
            entries.append((chapter.alignmentFile, alignURL, fileSize(at: alignURL)))
            if chapter.durationMs > 0, fm.fileExists(atPath: audioURL.path) {
                entries.append((chapter.audioFile, audioURL, fileSize(at: audioURL)))
            }
            let alignment = try JSONDecoder().decode(ChapterAlignment.self, from: Data(contentsOf: alignURL))
            illustrations.formUnion(alignment.imageFiles)
        }

        if chapterCount == 0 {
            throw BookPackageError.noDownloadedChapters
        }
        for path in illustrations.sorted() {
            guard ChapterAlignment.isImageFile(path) else { throw BookPackageError.unsafeRelativePath(path) }
            let image = bookDirectory.appendingPathComponent(path)
            guard fm.fileExists(atPath: image.path) else { throw BookPackageError.corruptedArchive }
            entries.append((path, image, fileSize(at: image)))
        }
        return entries
    }

    static func exportPackage(
        book: BookManifest,
        chapterIds: Set<String>?,
        bookDirectory: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let entries = try collectExportEntries(book: book, chapterIds: chapterIds, bookDirectory: bookDirectory)
        let totalBytes = max(1, entries.reduce(UInt64(0)) { $0 + $1.size })

        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let exportDir = fm.temporaryDirectory.appendingPathComponent("YuTingExport", isDirectory: true)
            try? fm.createDirectory(at: exportDir, withIntermediateDirectories: true)

            let safeTitle = sanitizeFilename(book.title)
            let outURL = exportDir.appendingPathComponent("\(safeTitle).yutingbook")
            if fm.fileExists(atPath: outURL.path) {
                try fm.removeItem(at: outURL)
            }
            fm.createFile(atPath: outURL.path, contents: nil)
            let writer = try FileHandle(forWritingTo: outURL)
            defer { try? writer.close() }

            var header = Data(magicBytes)
            header.append(formatVersion)
            header.append(littleEndian: UInt32(entries.count))
            try writer.write(contentsOf: header)

            var writtenBytes: UInt64 = 0
            for entry in entries {
                let pathData = Data(entry.relativePath.utf8)
                var meta = Data()
                meta.append(littleEndian: UInt16(pathData.count))
                meta.append(pathData)
                meta.append(littleEndian: entry.size)
                try writer.write(contentsOf: meta)

                let reader = try FileHandle(forReadingFrom: entry.url)
                defer { try? reader.close() }
                while true {
                    let chunk = try reader.read(upToCount: chunkSize) ?? Data()
                    if chunk.isEmpty { break }
                    try writer.write(contentsOf: chunk)
                    writtenBytes += UInt64(chunk.count)
                    progress(min(1.0, Double(writtenBytes) / Double(totalBytes)))
                }
            }
            progress(1.0)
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
            let totalSize = max(1, fileSize(at: sourceURL))
            let reader = try FileHandle(forReadingFrom: sourceURL)
            defer { try? reader.close() }

            let header = try readExact(from: reader, count: 9)
            guard Array(header.prefix(4)) == magicBytes else {
                throw BookPackageError.invalidMagicHeader
            }
            let version = header[4]
            guard version == formatVersion else {
                throw BookPackageError.unsupportedVersion(version)
            }
            let fileCount = header.readUInt32LE(at: 5)

            let stagingDir = fm.temporaryDirectory.appendingPathComponent("YuTingImport_\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: stagingDir) }

            var readBytes: UInt64 = 9
            for _ in 0..<fileCount {
                let pathLenData = try readExact(from: reader, count: 2)
                let pathLen = Int(pathLenData.readUInt16LE(at: 0))
                let pathData = try readExact(from: reader, count: pathLen)
                guard let relPath = String(data: pathData, encoding: .utf8),
                      isSafeRelativePath(relPath) else {
                    throw BookPackageError.unsafeRelativePath(String(data: pathData, encoding: .utf8) ?? "")
                }

                let sizeData = try readExact(from: reader, count: 8)
                let fileLen = sizeData.readUInt64LE(at: 0)
                readBytes += UInt64(2 + pathLen + 8)

                let targetFile = stagingDir.appendingPathComponent(relPath)
                try fm.createDirectory(at: targetFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                fm.createFile(atPath: targetFile.path, contents: nil)
                let writer = try FileHandle(forWritingTo: targetFile)
                defer { try? writer.close() }

                var remaining = fileLen
                while remaining > 0 {
                    let toRead = Int(min(UInt64(chunkSize), remaining))
                    let chunk = try readExact(from: reader, count: toRead)
                    try writer.write(contentsOf: chunk)
                    remaining -= UInt64(chunk.count)
                    readBytes += UInt64(chunk.count)
                    progress(min(1.0, Double(readBytes) / Double(totalSize)))
                }
            }

            let manifestURL = stagingDir.appendingPathComponent("book.json")
            guard fm.fileExists(atPath: manifestURL.path),
                  let manifestData = try? Data(contentsOf: manifestURL),
                  let manifest = try? JSONDecoder().decode(BookManifest.self, from: manifestData) else {
                throw BookPackageError.missingManifest
            }

            let destBookDir = rootDirectory.appendingPathComponent(manifest.bookId, isDirectory: true)
            try mergeDirectory(from: stagingDir, to: destBookDir)
            progress(1.0)
            return manifest
        }.value
    }

    static func mergeDirectory(from sourceDir: URL, to destDir: URL) throws {
        let fm = FileManager.default
        let manifestURL = destDir.appendingPathComponent("book.json")
        let existing = (try? Data(contentsOf: manifestURL)).flatMap { try? JSONDecoder().decode(BookManifest.self, from: $0) }
        let manifestData = try Data(contentsOf: sourceDir.appendingPathComponent("book.json"))
        var manifest = try JSONDecoder().decode(BookManifest.self, from: manifestData)
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        guard let enumerator = fm.enumerator(
            at: sourceDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let basePath = sourceDir.standardizedFileURL.path
        while let itemURL = enumerator.nextObject() as? URL {
            let values = try itemURL.resourceValues(forKeys: [.isDirectoryKey])
            let itemPath = itemURL.standardizedFileURL.path
            guard itemPath.hasPrefix(basePath) else { continue }
            var rel = String(itemPath.dropFirst(basePath.count))
            if rel.hasPrefix("/") { rel.removeFirst() }
            guard rel != "book.json", isSafeRelativePath(rel) else { continue }

            let targetURL = destDir.appendingPathComponent(rel, isDirectory: values.isDirectory ?? false)
            if values.isDirectory == true {
                try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
            } else {
                try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: targetURL.path) {
                    try fm.removeItem(at: targetURL)
                }
                try fm.copyItem(at: itemURL, to: targetURL)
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
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("\\") else { return false }
        let components = path.split(separator: "/")
        guard !components.isEmpty else { return false }
        return !components.contains { $0 == ".." || $0 == "." }
    }

    private static func fileSize(at url: URL) -> UInt64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    private static func readExact(from handle: FileHandle, count: Int) throws -> Data {
        if count == 0 { return Data() }
        var collected = Data()
        collected.reserveCapacity(count)
        while collected.count < count {
            let chunk = try handle.read(upToCount: count - collected.count) ?? Data()
            if chunk.isEmpty {
                throw BookPackageError.corruptedArchive
            }
            collected.append(chunk)
        }
        return collected
    }

    private static func sanitizeFilename(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\?%*|\"<>:")
        let cleaned = name.components(separatedBy: invalid).joined(separator: "_")
        return cleaned.isEmpty ? "yuting_book" : cleaned
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    func readUInt16LE(at offset: Int) -> UInt16 {
        var value: UInt16 = 0
        _ = Swift.withUnsafeMutableBytes(of: &value) { dst in
            copyBytes(to: dst, from: offset..<(offset + 2))
        }
        return UInt16(littleEndian: value)
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        _ = Swift.withUnsafeMutableBytes(of: &value) { dst in
            copyBytes(to: dst, from: offset..<(offset + 4))
        }
        return UInt32(littleEndian: value)
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        _ = Swift.withUnsafeMutableBytes(of: &value) { dst in
            copyBytes(to: dst, from: offset..<(offset + 8))
        }
        return UInt64(littleEndian: value)
    }
}
