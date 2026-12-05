import CryptoKit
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

    static func scanForAPI(audiobooksDir: URL) -> [RemoteBookDTO] {
        scanForUI(audiobooksDir: audiobooksDir).map(\.dto)
    }

    static func scanForUI(audiobooksDir: URL) -> [LocalBookSummary] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: audiobooksDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let sortedDirs = children
            .filter { url in
                (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var results: [LocalBookSummary] = []

        for dir in sortedDirs {
            let manifestURL = dir.appendingPathComponent("book.json")
            guard fm.fileExists(atPath: manifestURL.path),
                  let data = try? Data(contentsOf: manifestURL),
                  let manifest = try? JSONDecoder().decode(RawManifest.self, from: data) else {
                continue
            }

            let bookId = (manifest.bookId?.isEmpty == false ? manifest.bookId : nil) ?? dir.lastPathComponent
            var coverURLString: String?
            var coverFileURL: URL?
            if let coverName = manifest.coverImage, !coverName.isEmpty {
                let candidate = dir.appendingPathComponent(coverName)
                if fm.fileExists(atPath: candidate.path) {
                    coverURLString = "/books/\(bookId)/\(coverName)"
                    coverFileURL = candidate
                }
            }

            let chaptersOut = remoteChapters(manifest.chapters ?? [], in: dir, bookId: bookId)
            let ready = chaptersOut.filter(\.ready)
            let chapterAudioFiles = Dictionary(uniqueKeysWithValues: ready.map { chapter in
                let prefix = "/books/\(bookId)/"
                return (chapter.id, dir.appendingPathComponent(String(chapter.audioUrl.dropFirst(prefix.count))))
            })
            let voiceVersions = (manifest.voiceVersions ?? []).compactMap { version -> RemoteVoiceVersion? in
                let chapters = remoteChapters(version.chapters, in: dir, bookId: bookId).filter(\.ready)
                guard !chapters.isEmpty else { return nil }
                return RemoteVoiceVersion(id: version.id, label: version.label, chapters: chapters)
            }

            let dto = RemoteBookDTO(
                bookId: bookId,
                title: manifest.title ?? bookId,
                author: manifest.author ?? "未知作者",
                authorGender: manifest.authorGender ?? "unknown",
                coverUrl: coverURLString,
                bookJsonUrl: "/books/\(bookId)/book.json",
                totalChapters: chaptersOut.count,
                readyChapters: ready.count,
                totalDurationMs: ready.reduce(0) { $0 + $1.durationMs },
                totalBytes: ready.reduce(0) { $0 + $1.audioBytes },
                voiceMode: manifest.voiceProfile?.mode ?? "custom_voice",
                chapters: chaptersOut,
                voiceVersions: voiceVersions
            )

            results.append(
                LocalBookSummary(
                    dto: dto,
                    bookDirURL: dir,
                    coverFileURL: coverFileURL,
                    chapterAudioFiles: chapterAudioFiles,
                    publicAuthorRecording: publicAuthorRecording(in: dir, author: dto.author),
                    modelId: manifest.voiceProfile?.modelId,
                    speaker: manifest.voiceProfile?.speaker,
                    cloneStrategy: manifest.voiceProfile?.cloneStrategy,
                    refAudio: manifest.voiceProfile?.refAudio,
                    sourceFile: manifest.sourceFile
                )
            )
        }

        return results
    }

    private static func remoteChapters(
        _ chapters: [RawManifest.RawChapter], in dir: URL, bookId: String
    ) -> [RemoteChapterDTO] {
        let fm = FileManager.default
        return chapters.map { ch in
            let audioRel = ch.audioFile ?? ""
            let alignRel = ch.alignmentFile ?? ""
            let audioURL = dir.appendingPathComponent(audioRel)
            let alignURL = dir.appendingPathComponent(alignRel)
            let durMs = ch.durationMs ?? 0

            let audioVersion = audioRel.isEmpty ? nil : LocalHTTPServer.fileVersion(at: audioURL)
            let alignExists = !alignRel.isEmpty && fm.fileExists(atPath: alignURL.path)
            let audioBytes = audioVersion?.size ?? 0
            let ready = audioBytes > 0 && alignExists && durMs > 0

            return RemoteChapterDTO(
                    id: ch.id,
                    index: ch.index,
                    title: ch.title,
                    kind: ch.kind,
                    audioUrl: "/books/\(bookId)/\(audioRel)",
                    alignmentUrl: "/books/\(bookId)/\(alignRel)",
                    durationMs: durMs,
                    charCount: ch.charCount ?? 0,
                    sentenceCount: ch.sentenceCount ?? 0,
                    audioBytes: audioBytes,
                    audioETag: audioVersion?.tag,
                    ready: ready,
                    readable: alignExists
            )
        }
    }

    private static func publicAuthorRecording(in bookDir: URL, author: String) -> PublicAuthorRecording? {
        // 与合成流程使用同一个作者索引，避免书目资料改动后误用另外一位作者的录音。
        let normalized = author
            .replacingOccurrences(of: #"^[\[\(（【][^\]\)）】]{1,8}[\]\)）】]\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*[\[\(（【].*?[\]\)）】]\s*$"#, with: "", options: .regularExpression)
            .precomposedStringWithCompatibilityMapping
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        let name = String(String.UnicodeScalarView(normalized.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber:
                return true
            default:
                return false
            }
        }))
        guard !name.isEmpty else { return nil }

        let key = SHA256.hash(data: Data(name.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let cacheDir = bookDir.appendingPathComponent("voice/.public-author", isDirectory: true)
        let indexURL = cacheDir.appendingPathComponent("\(key).json")
        guard let data = try? Data(contentsOf: indexURL),
              let recording = try? JSONDecoder().decode(RawPublicAuthorRecording.self, from: data),
              recording.file.range(of: #"^author_[a-f0-9]{16}\.wav$"#, options: .regularExpression) != nil else {
            return nil
        }
        let audioURL = cacheDir.appendingPathComponent(recording.file)
        guard (try? audioURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        let sourceURL = URL(string: recording.source)
        return PublicAuthorRecording(audioURL: audioURL, sourceURL: sourceURL?.scheme == "https" ? sourceURL : nil)
    }
}
