import AVFoundation
import Foundation

/// 统一串行配置全局 `AVAudioSession`，防止主播放器与单字语音合成竞争并永久残留 `.duckOthers`。
final class AudioSessionCoordinator: @unchecked Sendable {
    static let shared = AudioSessionCoordinator()

    enum Mode: Equatable {
        case playback
        case speechDucking
    }

    private let queue = DispatchQueue(label: "com.gdy.yuting.audioSession", qos: .userInitiated)
    private var currentMode: Mode?

    private init() {}

    func ensureMode(_ target: Mode, force: Bool = false, completion: (@MainActor () -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            if force || self.currentMode != target {
                do {
                    let session = AVAudioSession.sharedInstance()
                    let options: AVAudioSession.CategoryOptions = (target == .speechDucking) ? [.duckOthers] : []
                    try session.setCategory(.playback, mode: .spokenAudio, options: options)
                    try session.setActive(true)
                    self.currentMode = target
                } catch {
                    // 模拟器或无音频硬件环境容错
                }
            }
            if let completion {
                Task { @MainActor in completion() }
            }
        }
    }

    func restorePlaybackAfterSpeech() {
        ensureMode(.playback, force: true)
    }
}

/// 认字卡与生字本专用离线单字慢速朗读服务（使用系统中文语音合成，不干扰主播放器音频进度）。
@MainActor
final class CharacterSpeechService: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    static let shared = CharacterSpeechService()

    @Published private(set) var isSpeaking: Bool = false

    private let synthesizer = AVSpeechSynthesizer()
    private let voice = AVSpeechSynthesisVoice(language: "zh-CN")
    private var speakGeneration: Int = 0

    private override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String, rate: Float = 0.36) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        speakGeneration &+= 1
        let activeGen = speakGeneration

        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }

        AudioSessionCoordinator.shared.ensureMode(.speechDucking) { [weak self] in
            guard let self, self.speakGeneration == activeGen else { return }
            let utterance = AVSpeechUtterance(string: trimmed)
            utterance.voice = self.voice
            utterance.rate = rate
            utterance.pitchMultiplier = 1.04
            self.isSpeaking = true
            self.synthesizer.speak(utterance)
        }
    }

    func stop() {
        speakGeneration &+= 1
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        if isSpeaking {
            isSpeaking = false
            AudioSessionCoordinator.shared.restorePlaybackAfterSpeech()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.isSpeaking = false
            AudioSessionCoordinator.shared.restorePlaybackAfterSpeech()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.isSpeaking = false
            AudioSessionCoordinator.shared.restorePlaybackAfterSpeech()
        }
    }
}
