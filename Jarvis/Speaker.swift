import Foundation
import AVFoundation

/// 管家式语音回复：中文朗读，可开关。自己封装苹果系统合成，不依赖第三方。
@MainActor
final class Speaker: ObservableObject {
    @Published var isSpeaking = false
    /// 播报说完/被停时回调，连续对话靠它自动继续听下一句。
    var onFinish: (() -> Void)?
    private let synth = AVSpeechSynthesizer()
    private let delegateBox = SpeakerDelegate()
    private var lastSpoken = ""
    private var lastSpokenAt = Date.distantPast

    init() {
        delegateBox.onChange = { [weak self] speaking in
            Task { @MainActor in
                guard let self else { return }
                self.isSpeaking = speaking
                if !speaking { self.onFinish?() }
            }
        }
        synth.delegate = delegateBox
    }

    func speak(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        // 播报去重：同一句短时间内不重复念，防刷屏
        if clean == lastSpoken, Date().timeIntervalSince(lastSpokenAt) < 8 {
            onFinish?()
            return
        }
        lastSpoken = clean
        lastSpokenAt = Date()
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
