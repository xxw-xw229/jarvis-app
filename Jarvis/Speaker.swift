import Foundation
import AVFoundation

/// 管家式语音回复：中文朗读，可开关。自己封装苹果系统合成，不依赖第三方。
///
/// 回调规矩（防抢听/防卡死）：
/// - `speak(_:onDone:)` 真说完（或被系统取消当前句）才回调 onDone；
/// - `stop()` 不触发任何回调——打断、思考期取消播报都不会误恢复聆听；
/// - 新 speak 替换旧播报时，旧 onDone 作废；用 utterance 身份识别，
///   旧播报迟到的 didCancel 不会误触发新播报的回调；
/// - 去重命中也要回调 onDone（正在念同一句就挂到当前句说完，
///   没在念就立即异步回调），免得比价跳转之类等回调的事卡死。
@MainActor
final class Speaker: ObservableObject {
    @Published var isSpeaking = false
    private let synth = AVSpeechSynthesizer()
    private let delegateBox = SpeakerDelegate()
    /// 当前正在念的 utterance，回调时验身份；stop/替换时先清掉，迟到回调一律忽略。
    private var currentUtterance: AVSpeechUtterance?
    private var currentOnDone: (() -> Void)?
    private var lastSpoken = ""
    private var lastSpokenAt = Date.distantPast

    init() {
        delegateBox.onEvent = { [weak self] kind, utterance in
            Task { @MainActor in self?.handle(kind: kind, utterance: utterance) }
        }
        synth.delegate = delegateBox
    }

    func speak(_ text: String, onDone: (() -> Void)? = nil) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            // 没东西可念也要回调，免得等回调的流程卡死
            if let onDone { DispatchQueue.main.async { onDone() } }
            return
        }
        // 播报去重：同一句短时间内不重复念，防刷屏；但 onDone 必须有着落
        if clean == lastSpoken, Date().timeIntervalSince(lastSpokenAt) < 8 {
            if currentUtterance != nil {
                // 正在念同一句：挂到当前句说完再回调，不提前跳转
                let prev = currentOnDone
                currentOnDone = { prev?(); onDone?() }
            } else if let onDone {
                DispatchQueue.main.async { onDone() }
            }
            return
        }
        lastSpoken = clean
        lastSpokenAt = Date()
        // 替换旧播报：先清身份和旧回调，再停旧句，旧 didCancel 迟到也认不出、不会误触发
        currentUtterance = nil
        currentOnDone = nil
        if synth.isSpeaking || synth.isPaused { synth.stopSpeaking(at: .immediate) }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        let utterance = AVSpeechUtterance(string: clean)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = 0.52
        utterance.pitchMultiplier = 0.95
        utterance.volume = 1.0
        currentUtterance = utterance
        currentOnDone = onDone
        isSpeaking = true
        synth.speak(utterance)
    }

    /// 立刻停念，不触发任何回调。打断/退下/关语音都走这里。
    func stop() {
        currentUtterance = nil
        currentOnDone = nil
        if synth.isSpeaking || synth.isPaused { synth.stopSpeaking(at: .immediate) }
        isSpeaking = false
    }

    private func handle(kind: SpeakerDelegate.Kind, utterance: AVSpeechUtterance) {
        // 只认当前句；旧句被替换/停掉后迟到的回调直接忽略
        guard utterance === currentUtterance else { return }
        switch kind {
        case .started:
            isSpeaking = true
        case .finished, .cancelled:
            // finished=真说完；cancelled 到这里说明是系统打断当前句
            // （自己 stop/替换时身份已先清掉，进不来），两种都回调，免得流程卡死
            currentUtterance = nil
            let done = currentOnDone
            currentOnDone = nil
            isSpeaking = false
            done?()
        }
    }
}

private final class SpeakerDelegate: NSObject, AVSpeechSynthesizerDelegate {
    enum Kind { case started, finished, cancelled }
    var onEvent: ((Kind, AVSpeechUtterance) -> Void)?
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) { onEvent?(.started, utterance) }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { onEvent?(.finished, utterance) }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { onEvent?(.cancelled, utterance) }
}
