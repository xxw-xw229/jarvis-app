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

    /// 系统里最自然的中文音色：优先先生在设置里选的，其次高级版/增强版音色，
    /// 再按已知更自然的音色名排，最后才用系统默认。方舟语音合成免费额度只有
    /// 约 5000 字符且要另行开通、接口也不同，接了很快耗尽还要先生折腾，
    /// 所以用系统最佳音色（设置里可下载高级版，下载后自动优先用）。
    static func chineseVoices() -> [AVSpeechSynthesisVoice] {
        let zh = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("zh") }
        func rank(_ v: AVSpeechSynthesisVoice) -> Int {
            var r = 0
            switch v.quality {
            case .premium: r += 0
            case .enhanced: r += 10
            default: r += 20
            }
            // 已知更接近真人的中文音色优先（不同系统版本名字略有差异，模糊匹配）
            let natural = ["tingting", "ting-ting", "li-mu", "limu", "yu-shu", "yushu",
                           "mei-jia", "meijia", "sin-ji", "sinji", "xiao", "yun", "han"]
            let id = (v.identifier + " " + v.name).lowercased()
            if let i = natural.firstIndex(where: { id.contains($0) }) { r += i }
            else { r += 15 }
            if v.language == "zh-CN" { r -= 3 }
            return r
        }
        return zh.sorted { rank($0) < rank($1) }
    }

    static func bestVoice() -> AVSpeechSynthesisVoice? {
        let picked = UserDefaults.standard.string(forKey: "voiceIdentifier") ?? ""
        if !picked.isEmpty,
           let v = AVSpeechSynthesisVoice.speechVoices().first(where: { $0.identifier == picked }) {
            return v
        }
        return chineseVoices().first ?? AVSpeechSynthesisVoice(language: "zh-CN")
    }

    static var bestVoiceDescription: String {
        guard let v = bestVoice() else { return "系统默认中文音色" }
        let q: String
        switch v.quality {
        case .premium: q = "高级版"
        case .enhanced: q = "增强版"
        default: q = "标准版"
        }
        return "\(v.name)（\(q)）"
    }

    /// 念之前洗掉书面符号：星号井号链接念出来最像机器，一律去掉；
    /// 长句按标点断成短句逐句念、句间留自然停顿，像真人说话换气。
    static func spokenChunks(_ text: String) -> [String] {
        var t = text
        t = t.replacingOccurrences(of: "https?://\\S+", with: "", options: .regularExpression)
        for ch in ["*", "#", "`", "_", ">", "|"] { t = t.replacingOccurrences(of: ch, with: "") }
        t = t.replacingOccurrences(of: "——", with: "，")
        var chunks: [String] = []
        var cur = ""
        for ch in t {
            cur.append(ch)
            if "。！？!?；;".contains(ch) || (ch == "，" && cur.count >= 28) {
                let c = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                if !c.isEmpty { chunks.append(c) }
                cur = ""
            }
        }
        let tail = cur.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { chunks.append(tail) }
        return chunks.isEmpty ? [t] : chunks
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
        // 语速/音调读设置（默认比系统略慢一点、音调自然，不捏嗓子）
        let rate = UserDefaults.standard.object(forKey: "voiceRate") as? Double ?? 0.48
        let pitch = UserDefaults.standard.object(forKey: "voicePitch") as? Double ?? 1.0
        let voice = Self.bestVoice()
        let chunks = Self.spokenChunks(clean)
        var last: AVSpeechUtterance?
        for (i, chunk) in chunks.enumerated() {
            let u = AVSpeechUtterance(string: chunk)
            u.voice = voice
            // 长句稍慢、短句稍快，带一点真人语速起伏，不一条直线念到底
            u.rate = Float(min(0.62, max(0.38, rate + (chunk.count > 30 ? -0.015 : 0.01))))
            u.pitchMultiplier = Float(min(1.15, max(0.85, pitch)))
            u.volume = 1.0
            if i > 0 { u.preUtteranceDelay = 0.16 }        // 句间换气停顿
            u.postUtteranceDelay = i == chunks.count - 1 ? 0 : 0.05
            last = u
            synth.speak(u)
        }
        currentUtterance = last   // 只认最后一句说完才回调，中间句不误触发
        currentOnDone = onDone
        isSpeaking = true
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
