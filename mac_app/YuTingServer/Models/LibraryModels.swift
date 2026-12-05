import Foundation

struct HealthResponse: Codable, Sendable {
    let ok: Bool
    let service: String
}

struct RemoteBooksResponse: Codable, Sendable {
    let books: [RemoteBookDTO]
}

struct RemoteChapterDTO: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let index: Int
    let title: String
    let kind: String
    let audioUrl: String
    let alignmentUrl: String
    let durationMs: Int
    let charCount: Int
    let sentenceCount: Int
    let audioBytes: Int
    let audioETag: String?
    let ready: Bool
    let readable: Bool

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

struct RemoteVoiceVersion: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let chapters: [RemoteChapterDTO]
}

struct RemoteBookDTO: Codable, Identifiable, Equatable, Sendable {
    var id: String { bookId }
    let bookId: String
    let title: String
    let author: String
    let authorGender: String
    let coverUrl: String?
    let bookJsonUrl: String
    let totalChapters: Int
    let readyChapters: Int
    let totalDurationMs: Int
    let totalBytes: Int
    let voiceMode: String
    let chapters: [RemoteChapterDTO]
    let voiceVersions: [RemoteVoiceVersion]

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

struct LocalBookSummary: Identifiable, Equatable, Sendable {
    var id: String { dto.bookId }
    let dto: RemoteBookDTO
    let bookDirURL: URL
    let coverFileURL: URL?
    let chapterAudioFiles: [String: URL]
    let publicAuthorRecording: PublicAuthorRecording?
    let modelId: String?
    let speaker: String?
    let cloneStrategy: String?
    let refAudio: String?
    let sourceFile: String?

    var hasAuthorIntro: Bool {
        dto.chapters.contains(where: { $0.kind == "author_intro" })
    }

    var hasBookOverview: Bool {
        dto.chapters.contains(where: { $0.kind == "overview" })
    }

    var hasCompleteIntros: Bool {
        hasAuthorIntro && hasBookOverview
    }

    var shortModelName: String? {
        guard let modelId, !modelId.isEmpty else { return nil }
        return PipelineConfig.shortModelDisplay(modelId)
    }
}

struct PublicAuthorRecording: Equatable, Sendable {
    let audioURL: URL
    let sourceURL: URL?
}

struct IntroParagraphDraft: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var kind: String
    var text: String

    enum CodingKeys: String, CodingKey {
        case kind, text
    }

    init(id: UUID = UUID(), kind: String = "body", text: String) {
        self.id = id
        self.kind = kind
        self.text = text
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = UUID()
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "body"
        self.text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
    }
}

struct IntroScriptDoc: Codable, Equatable, Sendable {
    var title: String
    var authorGender: String?
    var refLang: String?
    var sources: [String]?
    var paragraphs: [IntroParagraphDraft]

    enum CodingKeys: String, CodingKey {
        case title, sources, paragraphs
        case authorGender = "author_gender"
        case refLang = "ref_lang"
    }
}

struct RequestLogEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    let timestamp: Date
    let clientIP: String
    let method: String
    let path: String
    let statusCode: Int
    let responseBytes: Int
}

enum PipelineTaskKind: String, Sendable {
    case parse = "导入电子书"
    case generateIntro = "生成导读"
    case syncIntro = "同步导读"
    case synthesize = "合成有声书"
    case findAuthorVoice = "查找作者原声"
    case sampleVoices = "生成音色样本"
    case verify = "校验书库"
}

@MainActor
final class LiveSynthesisSession {
    let bookId: String
    let chapterIds: Set<String>
    let directory: URL
    var finished = false

    init(bookId: String, chapterIds: Set<String>) throws {
        self.bookId = bookId
        self.chapterIds = chapterIds
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuting-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }
}

struct PipelineProgress: Equatable, Sendable {
    var taskKind: PipelineTaskKind
    var bookId: String
    var chapterId: String
    var current: Int
    var total: Int
    var previewText: String

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1.0, max(0.0, Double(current) / Double(total)))
    }
}

enum Formatters {
    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    static func timestamp(_ date: Date) -> String {
        timeFormatter.string(from: date)
    }

    static func durationSummary(ms: Int) -> String {
        guard ms > 0 else { return "0分钟" }
        let totalSecs = ms / 1000
        let mins = totalSecs / 60
        if mins >= 60 {
            return "\(mins / 60)小时\(mins % 60)分"
        }
        if mins > 0 {
            return "\(mins)分钟"
        }
        return "\(totalSecs)秒"
    }

    static func chapterDuration(ms: Int) -> String {
        guard ms > 0 else { return "未合成" }
        let secs = ms / 1000
        let h = secs / 3600
        let m = (secs % 3600) / 60
        let s = secs % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    static func fileSizeSummary(bytes: Int) -> String {
        guard bytes > 0 else { return "0 MB" }
        let mb = Double(bytes) / (1024.0 * 1024.0)
        if mb >= 1024 {
            return String(format: "%.1f GB", mb / 1024.0)
        }
        return String(format: "%.1f MB", max(0.1, mb))
    }

    static func kindBadge(_ kind: String) -> String {
        switch kind {
        case "author_intro": return "作者"
        case "overview": return "概览"
        case "preface": return "序"
        case "epilogue": return "后记"
        default: return "正文"
        }
    }
}
