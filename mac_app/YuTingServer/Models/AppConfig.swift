import Foundation

enum TTSEngine: String, CaseIterable, Codable, Identifiable, Sendable {
    case cosyVoice3RL = "cosyvoice3-rl"
    case qwen

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cosyVoice3RL: "CosyVoice 3 RL"
        case .qwen: "Qwen3-TTS"
        }
    }
}

enum SynthesisVoiceMode: String {
    case authorPreferred = "auto"
    case preset = "custom_voice"
}

struct PipelineConfig: Codable, Equatable, Sendable {
    static let supportDirectory = URL.applicationSupportDirectory.appendingPathComponent("YuTingServer", isDirectory: true)

    static let bundledPipeline: URL? = {
        guard let directory = Bundle.main.resourceURL?.appendingPathComponent("audiobook_pipeline", isDirectory: true),
              FileManager.default.fileExists(atPath: directory.appendingPathComponent("pyproject.toml").path) else {
            return nil
        }
        return directory
    }()

    private static let sourcePipeline: URL? = {
        guard bundledPipeline == nil else { return nil }
        var directory = Bundle.main.bundleURL.deletingLastPathComponent()
        while directory.path != "/" {
            let candidate = directory.appendingPathComponent("audiobook_pipeline", isDirectory: true)
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("pyproject.toml").path) {
                return candidate
            }
            directory.deleteLastPathComponent()
        }
        return nil
    }()

    private static let defaultUVPath = {
        let userPath = URL.homeDirectory.appendingPathComponent(".local/bin/uv").path
        return [userPath, "/opt/homebrew/bin/uv", "/usr/local/bin/uv"]
            .first { FileManager.default.isExecutableFile(atPath: $0) } ?? userPath
    }()

    var audiobooksDir: String = (PipelineConfig.sourcePipeline?.deletingLastPathComponent().appendingPathComponent("audiobooks")
        ?? PipelineConfig.supportDirectory.appendingPathComponent("Audiobooks")).path
    var port: Int = 8765
    var autoStartServer: Bool = true
    var pipelineDir: String = (PipelineConfig.bundledPipeline ?? PipelineConfig.sourcePipeline
        ?? PipelineConfig.supportDirectory.appendingPathComponent("audiobook_pipeline")).path
    var uvPath: String = PipelineConfig.defaultUVPath

    // 模型配置
    var ttsEngine: TTSEngine = .cosyVoice3RL
    var customVoiceModelId: String = "mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-bf16"
    var voiceCloneModelId: String = "mlx-community/Qwen3-TTS-12Hz-1.7B-Base-8bit"

    // 默认配音与克隆策略
    var defaultSpeaker: String = "uncle_fu"
    var cloneStrategy: String = "auto"     // auto | xvector | icl
    var targetLanguage: String = "chinese" // chinese | english | japanese

    // 采样推理参数与批量并发
    var temperature: Double = 0.65
    var topP: Double = 0.90
    var repetitionPenalty: Double = 1.05
    var batchSize: Int = 4

    // 导读生成配置（作者简介与写作背景 + 全书概览）
    var autoGenerateIntroOnImport: Bool = true
    var llmBaseURL: String = ""
    var llmAPIKey: String = ""
    var llmModel: String = ""

    static let `default` = PipelineConfig()

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let def = PipelineConfig.default
        audiobooksDir = try c.decodeIfPresent(String.self, forKey: .audiobooksDir) ?? def.audiobooksDir
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? def.port
        autoStartServer = try c.decodeIfPresent(Bool.self, forKey: .autoStartServer) ?? def.autoStartServer
        pipelineDir = try c.decodeIfPresent(String.self, forKey: .pipelineDir) ?? def.pipelineDir
        uvPath = try c.decodeIfPresent(String.self, forKey: .uvPath) ?? def.uvPath
        ttsEngine = (try? c.decode(TTSEngine.self, forKey: .ttsEngine)) ?? def.ttsEngine
        customVoiceModelId = try c.decodeIfPresent(String.self, forKey: .customVoiceModelId) ?? def.customVoiceModelId
        voiceCloneModelId = try c.decodeIfPresent(String.self, forKey: .voiceCloneModelId) ?? def.voiceCloneModelId
        defaultSpeaker = try c.decodeIfPresent(String.self, forKey: .defaultSpeaker) ?? def.defaultSpeaker
        cloneStrategy = try c.decodeIfPresent(String.self, forKey: .cloneStrategy) ?? def.cloneStrategy
        targetLanguage = try c.decodeIfPresent(String.self, forKey: .targetLanguage) ?? def.targetLanguage
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? def.temperature
        topP = try c.decodeIfPresent(Double.self, forKey: .topP) ?? def.topP
        repetitionPenalty = try c.decodeIfPresent(Double.self, forKey: .repetitionPenalty) ?? def.repetitionPenalty
        batchSize = try c.decodeIfPresent(Int.self, forKey: .batchSize) ?? def.batchSize
        autoGenerateIntroOnImport = try c.decodeIfPresent(Bool.self, forKey: .autoGenerateIntroOnImport) ?? def.autoGenerateIntroOnImport
        llmBaseURL = try c.decodeIfPresent(String.self, forKey: .llmBaseURL) ?? def.llmBaseURL
        llmAPIKey = try c.decodeIfPresent(String.self, forKey: .llmAPIKey) ?? def.llmAPIKey
        llmModel = try c.decodeIfPresent(String.self, forKey: .llmModel) ?? def.llmModel
    }

    static let presetCustomVoiceModels: [String] = [
        "mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-bf16",
        "mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-8bit",
        "mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-bf16",
        "mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-8bit",
    ]

    static let presetVoiceCloneModels: [String] = [
        "mlx-community/Qwen3-TTS-12Hz-1.7B-Base-8bit",
        "mlx-community/Qwen3-TTS-12Hz-1.7B-Base-bf16",
        "mlx-community/Qwen3-TTS-12Hz-0.6B-Base-8bit",
        "mlx-community/Qwen3-TTS-12Hz-0.6B-Base-bf16",
    ]

    static var presetSpeakerGroups: [(title: String, speakers: [(id: String, label: String)])] {
        [
            (String(localized: "普通音色"), [
                ("uncle_fu", String(localized: "沉稳学者男声")),
                ("serena", String(localized: "温和知性女声")),
                ("vivian", String(localized: "清亮女声")),
                ("dylan", String(localized: "北京青年男声")),
                ("eric", String(localized: "四川青年男声")),
                ("ryan", String(localized: "英文男声")),
                ("aiden", String(localized: "英文青年男声")),
                ("ono_anna", String(localized: "日语轻快女声")),
                ("sohee", String(localized: "韩语温柔女声")),
            ]),
            (String(localized: "合成童声"), [
                ("child_boy", String(localized: "自然男童")),
                ("child_girl", String(localized: "清亮女童")),
                ("child_playful", String(localized: "活泼童声")),
            ]),
        ]
    }

    private static let presetSpeakerLabelsById: [String: String] = Dictionary(
        uniqueKeysWithValues: presetSpeakerGroups.flatMap(\.speakers)
    )

    static func presetSpeakerLabel(_ id: String) -> String? {
        presetSpeakerLabelsById[id]
    }

    static var presetTargetLanguages: [(id: String, label: String)] {
        [
            ("chinese", String(localized: "中文 (chinese)")),
            ("english", String(localized: "英文 (english)")),
            ("japanese", String(localized: "日文 (japanese)")),
            ("korean", String(localized: "韩文 (korean)")),
        ]
    }

    static func shortModelDisplay(_ fullId: String) -> String {
        let last = fullId.split(separator: "/").last.map(String.init) ?? fullId
        if last.hasPrefix("Qwen3-TTS-12Hz-") {
            return String(last.dropFirst("Qwen3-TTS-12Hz-".count))
        }
        return last
    }

    static func discoverCachedHuggingFaceModels() -> [String] {
        let hubURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: hubURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var models: [String] = []
        for url in items {
            let name = url.lastPathComponent
            guard name.hasPrefix("models--") else { continue }
            let rest = String(name.dropFirst("models--".count))
            guard let sep = rest.range(of: "--") else { continue }
            let org = rest[..<sep.lowerBound]
            let repo = rest[sep.upperBound...]
            if !org.isEmpty && !repo.isEmpty {
                models.append("\(org)/\(repo)")
            }
        }
        return models.sorted()
    }
}

enum ConfigStorage {
    private static let key = "com.gdy.yuting.server.config.v1"

    static func load() -> PipelineConfig {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(PipelineConfig.self, from: data) else {
            return .default
        }
        return decoded
    }

    static func save(_ config: PipelineConfig) {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
