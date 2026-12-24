import Foundation
import AVFoundation

/// 管家式语音回复：中文朗读，可开关。自己封装苹果系统合成，不依赖第三方。
@MainActor
final class Speaker: ObservableObject {
    @Published var isSpeaking = false
    private let synth = AVSpeechSynthesizer()
    private let delegateBox = SpeakerDelegate()

    init() {
        delegateBox.onChange = { [weak self] speaking in
            Task { @MainActor in self?.isSpeaking = speaking }
        }
        synth.delegate = delegateBox
    }

    func speak(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        stop()
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        let utterance = AVSpeechUtterance(string: clean)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = 0.52
        utterance.pitchMultiplier = 0.95
        utterance.volume = 1.0
        synth.speak(utterance)
    }

    func stop() {
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        isSpeaking = false
    }
}

private final class SpeakerDelegate: NSObject, AVSpeechSynthesizerDelegate {
    var onChange: ((Bool) -> Void)?
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) { onChange?(true) }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { onChange?(false) }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { onChange?(false) }
}
