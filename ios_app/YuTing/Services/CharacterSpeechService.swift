import AVFoundation
import Foundation

/// 认字卡与生字本专用离线单字慢速朗读服务（使用系统中文语音合成，不干扰主播放器音频进度）。
@MainActor
final class CharacterSpeechService: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    static let shared = CharacterSpeechService()

    @Published private(set) var isSpeaking: Bool = false

    private let synthesizer = AVSpeechSynthesizer()
    private let voice = AVSpeechSynthesisVoice(language: "zh-CN")
    private let audioSessionQueue = DispatchQueue(label: "com.gdy.yuting.speechAudioSession", qos: .userInitiated)
    private var isAudioSessionConfigured = false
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

        configureAudioSessionIfNeeded { [weak self] in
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
        isSpeaking = false
    }

    private func configureAudioSessionIfNeeded(completion: @escaping @MainActor () -> Void) {
        if isAudioSessionConfigured {
            completion()
            return
        }
        audioSessionQueue.async { [weak self] in
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try? session.setActive(true)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAudioSessionConfigured = true
                completion()
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.isSpeaking = false
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.isSpeaking = false
        }
    }
}
