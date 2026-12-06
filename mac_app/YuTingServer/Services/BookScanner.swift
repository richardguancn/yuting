import Foundation

enum BookScanner {
    private struct RawPublicAuthorRecording: Decodable {
        let file: String
        let source: String
    }

    private struct RawManifest: Decodable {
        struct RawVoiceProfile: Decodable {
            let mode: String?
            let modelId: String?
            let speaker: String?
            let cloneStrategy: String?
            let refAudio: String?

            enum CodingKeys: String, CodingKey {
                case mode, speaker
                case modelId = "model_id"
                case cloneStrategy = "clone_strategy"
                case refAudio = "ref_audio"
            }
        }

        struct RawChapter: Decodable {
            let id: String
            let index: Int
            let title: String
            let kind: String
            let audioFile: String?
            let alignmentFile: String?
            let durationMs: Int?
            let charCount: Int?
            let sentenceCount: Int?

            enum CodingKeys: String, CodingKey {
                case id, index, title, kind
                case audioFile = "audio_file"
                case alignmentFile = "alignment_file"
                case durationMs = "duration_ms"
                case charCount = "char_count"
                case sentenceCount = "sentence_count"
            }
        }

        struct RawVoiceVersion: Decodable {
            let id: String
            let label: String
            let chapters: [RawChapter]
        }

        let voiceVersions: [RawVoiceVersion]?
        let bookId: String?
        let title: String?
        let author: String?
        let authorGender: String?
        let coverImage: String?
        let sourceFile: String?
        let voiceProfile: RawVoiceProfile?
        let chapters: [RawChapter]?

        enum CodingKeys: String, CodingKey {
            case title, author, chapters
            case bookId = "book_id"
            case authorGender = "author_gender"
            case coverImage = "cover_image"
            case sourceFile = "source_file"
            case voiceProfile = "voice_profile"
            case voiceVersions = "voice_versions"
        }
    }

    private struct CachedBookEntry {
        let fingerprint: BookDirectoryFingerprint
        let summary: LocalBookSummary
    }

    private static let cacheLock = NSLock()
    private static var uiCache: [String: CachedBookEntry] = [:]
    private static var apiCache: [String: (BookDirectoryFingerprint, RemoteBookDTO)] = [:]

    static func scanForAPI(audiobooksDir: URL) -> [RemoteBookDTO] {
        let dirs = sortedBookDirectories(in: audiobooksDir)
        let decoder = JSONDecoder()
        var results: [RemoteBookDTO] = []
        results.reserveCapacity(dirs.count)

        for dir in dirs {
            guard let fp = BookDirectoryFingerprint.compute(for: dir) else { continue }
            cacheLock.lock()
            let hit = apiCache[dir.path]
            cacheLock.unlock()
            if let hit, hit.0 == fp {
                results.append(hit.1)
                continue
            }

            guard let built = buildDTO(in: dir, decoder: decoder) else { continue }
            cacheLock.lock()
            apiCache[dir.path] = (fp, built.dto)
            cacheLock.unlock()
            results.append(built.dto)
        }
        return results
    }

    static func scanForUI(audiobooksDir: URL) -> [LocalBookSummary] {
        let dirs = sortedBookDirectories(in: audiobooksDir)
        let decoder = JSONDecoder()
        var results: [LocalBookSummary] = []
        results.reserveCapacity(dirs.count)

        for dir in dirs {
            guard let fp = BookDirectoryFingerprint.compute(for: dir) else { continue }
            cacheLock.lock()
            let hit = uiCache[dir.path]
            cacheLock.unlock()
            if let hit, hit.fingerprint == fp {
                results.append(hit.summary)
                continue
            }

            guard let built = buildDTO(in: dir, decoder: decoder) else { continue }
            let summary = LocalBookSummary(
                dto: built.dto,
                bookDirURL: dir,
                coverFileURL: built.coverFileURL,
                chapterAudioFiles: built.chapterAudioFiles,
                publicAuthorRecording: publicAuthorRecording(in: dir, author: built.dto.author, decoder: decoder),
                modelId: built.manifest.voiceProfile?.modelId,
                speaker: built.manifest.voiceProfile?.speaker,
                cloneStrategy: built.manifest.voiceProfile?.cloneStrategy,
                refAudio: built.manifest.voiceProfile?.refAudio,
                sourceFile: built.manifest.sourceFile
            )
            cacheLock.lock()
            uiCache[dir.path] = CachedBookEntry(fingerprint: fp, summary: summary)
            apiCache[dir.path] = (fp, built.dto)
            cacheLock.unlock()
            results.append(summary)
        }
        return results
    }

    static func invalidateCache() {
        cacheLock.lock()
        uiCache.removeAll()
        apiCache.removeAll()
        cacheLock.unlock()
    }

    private static func sortedBookDirectories(in audiobooksDir: URL) -> [URL] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: audiobooksDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return children
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func buildDTO(
        in dir: URL,
        decoder: JSONDecoder
    ) -> (dto: RemoteBookDTO, manifest: RawManifest, coverFileURL: URL?, chapterAudioFiles: [String: URL])? {
        let fm = FileManager.default
        let manifestURL = dir.appendingPathComponent("book.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? decoder.decode(RawManifest.self, from: data) else {
            return nil
        }

        // 以目录名作为 HTTP 路由 slug，防止用户在 Finder 重命名目录后 URL 与服务器路由脱节。
        let routeSlug = dir.lastPathComponent
        let bookId = (manifest.bookId?.isEmpty == false ? manifest.bookId : nil) ?? routeSlug

        var coverURLString: String?
        var coverFileURL: URL?
        if let coverName = manifest.coverImage, !coverName.isEmpty,
           YuTingPathSafety.isAllowedPublicBookSubpath(coverName) {
            let candidate = dir.appendingPathComponent(coverName)
            if fm.fileExists(atPath: candidate.path) {
                coverURLString = BookScannerCore.makeBookResourceURL(routeBookId: routeSlug, relativePath: coverName)
                coverFileURL = candidate
            }
        }

        let sortedRawChapters = (manifest.chapters ?? []).sorted { $0.index < $1.index }
        let builtChapters = remoteChapters(sortedRawChapters, in: dir, routeSlug: routeSlug)
        let chaptersOut = builtChapters.map(\.dto)

        var audioFilePairs: [(String, URL)] = []
        for item in builtChapters where item.dto.ready {
            if let audioURL = item.audioURL {
                audioFilePairs.append((item.dto.id, audioURL))
            }
        }
        // 使用 uniquingKeysWith 避免损坏清单含重复 chapter id 触发 Dictionary(uniqueKeysWithValues:) 崩溃
        let chapterAudioFiles = Dictionary(audioFilePairs, uniquingKeysWith: { first, _ in first })
        let ready = chaptersOut.filter(\.ready)

        let voiceVersions = (manifest.voiceVersions ?? []).compactMap { version -> RemoteVoiceVersion? in
            let sortedVersionChapters = version.chapters.sorted { $0.index < $1.index }
            let chapters = remoteChapters(sortedVersionChapters, in: dir, routeSlug: routeSlug)
                .map(\.dto)
                .filter(\.ready)
            guard !chapters.isEmpty else { return nil }
            return RemoteVoiceVersion(id: version.id, label: version.label, chapters: chapters)
        }

        let dto = RemoteBookDTO(
            bookId: bookId,
            title: manifest.title ?? bookId,
            author: manifest.author ?? String(localized: "未知作者"),
            authorGender: manifest.authorGender ?? "unknown",
            coverUrl: coverURLString,
            bookJsonUrl: BookScannerCore.makeBookResourceURL(routeBookId: routeSlug, relativePath: "book.json"),
            totalChapters: chaptersOut.count,
            readyChapters: ready.count,
            totalDurationMs: ready.reduce(0) { $0 + $1.durationMs },
            totalBytes: ready.reduce(0) { $0 + $1.audioBytes },
            voiceMode: manifest.voiceProfile?.mode ?? "custom_voice",
            chapters: chaptersOut,
            voiceVersions: voiceVersions
        )

        return (dto, manifest, coverFileURL, chapterAudioFiles)
    }

    private static func remoteChapters(
        _ chapters: [RawManifest.RawChapter], in dir: URL, routeSlug: String
    ) -> [(dto: RemoteChapterDTO, audioURL: URL?)] {
        let fm = FileManager.default
        return chapters.map { ch in
            let audioRel = ch.audioFile ?? ""
            let alignRel = ch.alignmentFile ?? ""
            let audioURL = dir.appendingPathComponent(audioRel)
            let alignURL = dir.appendingPathComponent(alignRel)
            let durMs = ch.durationMs ?? 0

            let audioVersion = audioRel.isEmpty ? nil : BookScannerCore.fileVersion(at: audioURL)
            let alignExists = !alignRel.isEmpty && fm.fileExists(atPath: alignURL.path)
            let audioBytes = audioVersion?.size ?? 0
            let ready = audioBytes > 0 && alignExists && durMs > 0
            let quotedETag = audioVersion.map { "\"\($0.tag)\"" }

            let dto = RemoteChapterDTO(
                id: ch.id,
                index: ch.index,
                title: ch.title,
                kind: ch.kind,
                audioUrl: audioRel.isEmpty ? "" : BookScannerCore.makeBookResourceURL(routeBookId: routeSlug, relativePath: audioRel),
                alignmentUrl: alignRel.isEmpty ? "" : BookScannerCore.makeBookResourceURL(routeBookId: routeSlug, relativePath: alignRel),
                durationMs: durMs,
                charCount: ch.charCount ?? 0,
                sentenceCount: ch.sentenceCount ?? 0,
                audioBytes: audioBytes,
                audioETag: quotedETag,
                ready: ready,
                readable: alignExists
            )
            return (dto, ready ? audioURL : nil)
        }
    }

    private static func publicAuthorRecording(in bookDir: URL, author: String, decoder: JSONDecoder) -> PublicAuthorRecording? {
        guard let key = BookScannerCore.authorRecordingKey(for: author) else { return nil }
        let cacheDir = bookDir.appendingPathComponent("voice/.public-author", isDirectory: true)
        let indexURL = cacheDir.appendingPathComponent("\(key).json")
        guard let data = try? Data(contentsOf: indexURL),
              let recording = try? decoder.decode(RawPublicAuthorRecording.self, from: data),
              BookScannerCore.isValidAuthorWavFilename(recording.file) else {
            return nil
        }
        let audioURL = cacheDir.appendingPathComponent(recording.file)
        guard (try? audioURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        let sourceURL = URL(string: recording.source)
        return PublicAuthorRecording(audioURL: audioURL, sourceURL: sourceURL?.scheme == "https" ? sourceURL : nil)
    }
}
