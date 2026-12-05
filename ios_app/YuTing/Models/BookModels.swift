import Foundation

enum AuthorGender: String, Codable, Sendable {
    case male
    case female
    case unknown
}

enum ChapterKind: String, Codable, Sendable {
    case authorIntro = "author_intro"
    case overview
    case preface
    case chapter
    case epilogue

    var isGuide: Bool {
        self == .authorIntro || self == .overview
    }

    var badgeText: String {
        switch self {
        case .authorIntro: return "作者"
        case .overview: return "概览"
        case .preface: return "序"
        case .chapter: return "正文"
        case .epilogue: return "后记"
        }
    }
}

enum ParagraphKind: String, Codable, Sendable {
    case heading
    case subheading
    case body
    case quote
}

struct VoiceProfile: Codable, Equatable, Sendable {
    let provider: String
    let modelId: String
    let mode: String
    let speaker: String?
    let refAudio: String?
    let refText: String?
    let cloneStrategy: String?
    let refLang: String?
    let language: String?
    let sampleRate: Int?

    enum CodingKeys: String, CodingKey {
        case provider
        case modelId = "model_id"
        case mode
        case speaker
        case refAudio = "ref_audio"
        case refText = "ref_text"
        case cloneStrategy = "clone_strategy"
        case refLang = "ref_lang"
        case language
        case sampleRate = "sample_rate"
    }

    var displayLabel: String {
        if mode == "voice_clone" {
            return "作者原声克隆"
        }
        return speaker == "serena" ? "温和知性女声" : "沉稳学者男声"
    }
}

struct ChapterMeta: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let index: Int
    let title: String
    let kind: ChapterKind
    let audioFile: String
    let alignmentFile: String
    let durationMs: Int
    let charCount: Int
    let sentenceCount: Int

    enum CodingKeys: String, CodingKey {
        case id, index, title, kind
        case audioFile = "audio_file"
        case alignmentFile = "alignment_file"
        case durationMs = "duration_ms"
        case charCount = "char_count"
        case sentenceCount = "sentence_count"
    }

    var withoutAudio: ChapterMeta {
        ChapterMeta(id: id, index: index, title: title, kind: kind, audioFile: audioFile,
                    alignmentFile: alignmentFile, durationMs: 0, charCount: charCount, sentenceCount: sentenceCount)
    }
}

struct BookVoiceVersion: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let chapters: [ChapterMeta]
}

struct BookManifest: Codable, Identifiable, Equatable, Sendable {
    static let originalVoiceId = "original"
    var id: String { bookId }
    let bookId: String
    let title: String
    let author: String
    let authorGender: AuthorGender?
    let language: String
    let sourceFile: String?
    let coverImage: String?
    let voiceProfile: VoiceProfile?
    let chapters: [ChapterMeta]
    let voiceLabel: String?
    var voiceVersions: [BookVoiceVersion]?

    var originalVoiceLabel: String { voiceLabel ?? "原有录音" }

    func chapters(forVoice voiceId: String) -> [ChapterMeta] {
        guard let version = voiceVersions?.first(where: { $0.id == voiceId }) else { return chapters }
        let recorded = Dictionary(version.chapters.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return chapters.map { recorded[$0.id] ?? $0.withoutAudio }
    }

    mutating func preserveVoiceVersions(from existing: BookManifest) {
        guard existing.bookId == bookId, let previous = existing.voiceVersions, !previous.isEmpty else { return }
        var merged = previous
        for incoming in voiceVersions ?? [] {
            if let index = merged.firstIndex(where: { $0.id == incoming.id }) {
                var chapters = Dictionary(merged[index].chapters.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                for chapter in incoming.chapters { chapters[chapter.id] = chapter }
                merged[index] = BookVoiceVersion(id: incoming.id, label: incoming.label,
                                                 chapters: chapters.values.sorted { $0.index < $1.index })
            } else {
                merged.append(incoming)
            }
        }
        voiceVersions = merged
    }

    enum CodingKeys: String, CodingKey {
        case bookId = "book_id"
        case title, author
        case authorGender = "author_gender"
        case language
        case sourceFile = "source_file"
        case coverImage = "cover_image"
        case voiceProfile = "voice_profile"
        case voiceLabel = "voice_label"
        case voiceVersions = "voice_versions"
        case chapters
    }
}

struct ProsodyInfo: Codable, Equatable, Sendable {
    let label: String
    let pauseBeforeMs: Int
    let pauseAfterMs: Int
    let instruct: String

    enum CodingKeys: String, CodingKey {
        case label
        case pauseBeforeMs = "pause_before_ms"
        case pauseAfterMs = "pause_after_ms"
        case instruct
    }
}

struct SentenceItem: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let displayText: String
    let spokenText: String
    let prosody: ProsodyInfo
    let startMs: Int
    let endMs: Int
    let charStart: Int
    let charEnd: Int

    enum CodingKeys: String, CodingKey {
        case id
        case displayText = "display_text"
        case spokenText = "spoken_text"
        case prosody
        case startMs = "start_ms"
        case endMs = "end_ms"
        case charStart = "char_start"
        case charEnd = "char_end"
    }
}

struct ParagraphItem: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let kind: ParagraphKind
    let displayText: String
    let sentences: [SentenceItem]
    var imageFile: String? = nil
    var imageAlt: String? = nil
    var pdfPage: Int? = nil

    enum CodingKeys: String, CodingKey {
        case id, kind
        case displayText = "display_text"
        case sentences
        case imageFile = "image_file"
        case imageAlt = "image_alt"
        case pdfPage = "pdf_page"
    }
}

struct ChapterAlignment: Codable, Equatable, Sendable {
    let chapterId: String
    let title: String
    let kind: ChapterKind
    let audioFile: String
    let durationMs: Int
    let paragraphs: [ParagraphItem]

    var imageFiles: Set<String> { Set(paragraphs.compactMap(\.imageFile)) }

    static func isImageFile(_ path: String) -> Bool {
        path.range(of: #"^images/[a-f0-9]{64}\.(png|jpe?g|gif|webp|bmp|tiff?|heic)$"#, options: .regularExpression) != nil
    }

    enum CodingKeys: String, CodingKey {
        case chapterId = "chapter_id"
        case title, kind
        case audioFile = "audio_file"
        case durationMs = "duration_ms"
        case paragraphs
    }

    func flattenedSentences() -> [SentenceItem] {
        paragraphs.flatMap(\.sentences)
    }

    /// O(log N) 二分查找当前毫秒位置命中的句子，保证边听边定位零卡顿。
    static func findActiveSentence(in sentences: [SentenceItem], atMs ms: Int) -> SentenceItem? {
        guard !sentences.isEmpty else { return nil }
        var low = 0
        var high = sentences.count - 1
        var candidateIndex: Int?

        while low <= high {
            let mid = (low + high) / 2
            let item = sentences[mid]
            if item.startMs <= ms {
                candidateIndex = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }

        guard let idx = candidateIndex else { return sentences.first }
        let hit = sentences[idx]
        if ms <= hit.endMs + 380 {
            return hit
        }
        if idx + 1 < sentences.count {
            let next = sentences[idx + 1]
            if ms >= next.startMs - 120 {
                return next
            }
        }
        return hit
    }
}

// MARK: - Mac 局域网书库 API DTO

struct RemoteBooksResponse: Codable, Sendable {
    let books: [RemoteBookDTO]
}

struct RemoteChapterDTO: Codable, Identifiable, Sendable {
    let id: String
    let index: Int
    let title: String
    let kind: ChapterKind
    let audioUrl: String
    let alignmentUrl: String
    let durationMs: Int
    let charCount: Int
    let sentenceCount: Int
    let audioBytes: Int
    let audioETag: String?
    let ready: Bool
    var readable: Bool? = nil
    var canDownload: Bool { ready || readable == true }

    enum CodingKeys: String, CodingKey {
        case id, index, title, kind, ready, readable
        case audioUrl = "audio_url"
        case alignmentUrl = "alignment_url"
        case durationMs = "duration_ms"
        case charCount = "char_count"
        case sentenceCount = "sentence_count"
        case audioBytes = "audio_bytes"
        case audioETag = "audio_etag"
    }
}

struct RemoteVoiceVersion: Codable, Identifiable, Sendable {
    let id: String
    let label: String
    let chapters: [RemoteChapterDTO]
}

struct RemoteBookDTO: Codable, Identifiable, Sendable {
    var id: String { bookId }
    let bookId: String
    let title: String
    let author: String
    let authorGender: AuthorGender?
    let coverUrl: String?
    let bookJsonUrl: String
    let totalChapters: Int
    let readyChapters: Int
    let totalDurationMs: Int
    let totalBytes: Int
    let voiceMode: String
    let chapters: [RemoteChapterDTO]
    let voiceVersions: [RemoteVoiceVersion]?

    var voiceAudioBytes: Int {
        (voiceVersions ?? []).flatMap(\.chapters).filter(\.ready).reduce(0) { $0 + $1.audioBytes }
    }

    enum CodingKeys: String, CodingKey {
        case bookId = "book_id"
        case title, author, chapters
        case authorGender = "author_gender"
        case coverUrl = "cover_url"
        case bookJsonUrl = "book_json_url"
        case totalChapters = "total_chapters"
        case readyChapters = "ready_chapters"
        case totalDurationMs = "total_duration_ms"
        case totalBytes = "total_bytes"
        case voiceMode = "voice_mode"
        case voiceVersions = "voice_versions"
    }
}

enum TimeFormatter {
    static func string(fromSeconds totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let seconds = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    static func string(fromMs ms: Int) -> String {
        string(fromSeconds: max(0, ms) / 1000)
    }

    static func durationSummary(ms: Int) -> String {
        let mins = max(1, ms / 60000)
        if mins >= 60 {
            return "\(mins / 60)小时\(mins % 60)分"
        }
        return "\(mins)分钟"
    }

    static func fileSizeSummary(bytes: Int) -> String {
        let mb = Double(bytes) / (1024.0 * 1024.0)
        if mb >= 1024 {
            return String(format: "%.1f GB", mb / 1024.0)
        }
        return String(format: "%.1f MB", max(0.1, mb))
    }
}
