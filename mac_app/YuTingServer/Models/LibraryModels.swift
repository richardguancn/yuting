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

struct TaskLogLine: Identifiable, Equatable, Sendable {
    let id: UInt64
    let text: String
}

enum PipelineTaskKind: Sendable {
    case parse
    case generateIntro
    case syncIntro
    case synthesize
    case findAuthorVoice
    case sampleVoices
    case verify

    var displayName: String {
        switch self {
        case .parse: return String(localized: "导入电子书")
        case .generateIntro: return String(localized: "生成导读")
        case .syncIntro: return String(localized: "同步导读")
        case .synthesize: return String(localized: "合成有声书")
        case .findAuthorVoice: return String(localized: "查找作者原声")
        case .sampleVoices: return String(localized: "生成音色样本")
        case .verify: return String(localized: "校验书库")
        }
    }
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
    static func timestamp(_ date: Date) -> String {
        YuTingFormatters.clockTimeString(from: date)
    }

    static func durationSummary(ms: Int) -> String {
        guard ms > 0 else { return String(localized: "0分钟") }
        let totalSecs = ms / 1000
        if totalSecs < 60 {
            return String(localized: "\(totalSecs)秒")
        }
        return YuTingFormatters.durationSummary(ms: ms)
    }

    static func chapterDuration(ms: Int) -> String {
        guard ms > 0 else { return String(localized: "未合成") }
        return YuTingFormatters.timeString(fromMs: ms)
    }

    static func fileSizeSummary(bytes: Int) -> String {
        YuTingFormatters.fileSizeSummary(bytes: bytes)
    }

    static func kindBadge(_ kind: String) -> String {
        switch kind {
        case "author_intro": return String(localized: "作者")
        case "overview": return String(localized: "概览")
        case "preface": return String(localized: "序")
        case "epilogue": return String(localized: "后记")
        default: return String(localized: "正文")
        }
    }
}

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case en
    case ja
    case ko
    case es
    case fr
    case de
    case ptBR = "pt-BR"
    case it

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return String(localized: "跟随系统")
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        case .en: return "English"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .es: return "Español"
        case .fr: return "Français"
        case .de: return "Deutsch"
        case .ptBR: return "Português (Brasil)"
        case .it: return "Italiano"
        }
    }

    var resolvedLocale: Locale {
        switch self {
        case .system: return .autoupdatingCurrent
        default: return Locale(identifier: rawValue)
        }
    }

    static let defaultsKey = "yuting.server.appLanguage"

    static var saved: AppLanguage {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(AppLanguage.init) ?? .system
    }

    static func apply(_ language: AppLanguage) {
        UserDefaults.standard.set(language.rawValue, forKey: defaultsKey)
        if language == .system {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.set([language.rawValue], forKey: "AppleLanguages")
        }
    }
}
