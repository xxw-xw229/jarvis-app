import Foundation
import Speech
import AVFoundation

/// 语音输入：苹果系统识别，中文。带音量电平给全息圆环跳动，停顿自动收尾。
///
/// 规矩：
/// - `start(onFinal:)` 开始听，`stop()` 立刻停且不交付（暂停/打断用）；
/// - 每轮聆听有代次号，停掉或重开后旧授权/识别/计时回调一律作废，
///   不会出现「已经暂停了却自己开始听」；
/// - 没说话（静默超时/系统报无语音）交付空串，由上层数空识别次数；
///   真报错（没权限、麦克风起不来、识别服务出错）写 errorText，
///   上层据此停连续听并提示，不无限重启；
/// - 没在听时 stop() 是空操作，不动音频会话，免得误杀正在播报的语音。
@MainActor
final class SpeechRecognizer: ObservableObject {
    @Published var transcript = ""
    @Published var isListening = false
    @Published var errorText: String?
    @Published var level: Float = 0   // 0~1，圆环随声音涨缩

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let engine = AVAudioEngine()
    private var onFinal: ((String) -> Void)?
    private var silenceTimer: Timer?
    private var delivered = false
    private var sessionID = 0        // 代次：每次 start/stop 都递增
    private var activeSession: Int?  // 正在听的那一轮代次，nil=没在听

    func start(onFinal: @escaping (String) -> Void) {
        guard !isListening else { return }
        self.onFinal = onFinal
        delivered = false
        errorText = nil   // 先清掉，重复报错时上层 onChange 才能再次收到
        transcript = ""
        sessionID += 1
        let session = sessionID
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            Task { @MainActor in
                guard let self, self.sessionID == session, !self.isListening else { return }
                guard status == .authorized else {
                    self.errorText = "先生，没有语音识别权限，去设置里打开。"
                    return
                }
                self.begin(session: session)
            }
        }
    }

    /// 立刻停听，不交付半句。授权还没回来时停，授权回来也不会自己开始听。
    func stop() {
        sessionID += 1
        finish(deliver: false)
    }

    private func begin(session: Int) {
        transcript = ""
        errorText = nil
        level = 0
        activeSession = session
        guard let recognizer, recognizer.isAvailable else {
            errorText = "先生，语音识别暂时不可用，已暂停。点圆环再试。"
            finish(deliver: false)
            return
        }
        do {
            let sessionAudio = AVAudioSession.sharedInstance()
            try sessionAudio.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker])
            try sessionAudio.setActive(true, options: .notifyOthersOnDeactivation)

            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            request = req

            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0 else {
                errorText = "先生，麦克风不可用，已暂停。点圆环再试。"
                finish(deliver: false)
                return
            }
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                req.append(buffer)
                if let data = buffer.floatChannelData?[0] {
                    var sum: Float = 0
                    let n = Int(buffer.frameLength)
                    for i in stride(from: 0, to: n, by: 16) { sum += data[i] * data[i] }
                    let rms = sqrt(sum / Float(max(n / 16, 1)))
                    let lv = min(max(rms * 6, 0), 1)
                    Task { @MainActor in
                        guard let self, abs(lv - self.level) > 0.03 else { return }
                        self.level = lv
                    }
                }
            }
            engine.prepare()
            try engine.start()
            isListening = true
            armSilenceTimer(seconds: 8, session: session)   // 一直没说话，8 秒交空串

            task = recognizer.recognitionTask(with: req) { [weak self] result, error in
                Task { @MainActor in
                    guard let self, self.activeSession == session else { return }
                    if let result {
                        let text = result.bestTranscription.formattedString
                        if text != self.transcript {
                            self.transcript = text
                            self.armSilenceTimer(seconds: 2.2, session: session)  // 说完停顿自动收尾
                        }
                        if result.isFinal { self.finish(deliver: true) }
                    }
                    if let error { self.handleRecognitionError(error) }
                }
            }
        } catch {
            errorText = "先生，麦克风启动失败，已暂停。点圆环再试。"
            finish(deliver: false)
        }
    }

    /// 识别报错分两类：没说话不算错（交空串数次数），其余写 errorText 让上层停下来提示。
    private func handleRecognitionError(_ error: Error) {
        let ns = error as NSError
        let noSpeech = ns.domain == "kAFAssistantErrorDomain" && ns.code == 1110
        if !noSpeech, transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errorText = "先生，语音识别出错了，已暂停。点圆环再试。"
        }
        // 已听到话就把话交出去，不因尾巴报错丢指令；没听到交空串
        finish(deliver: true)
    }

    private func armSilenceTimer(seconds: TimeInterval, session: Int) {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.activeSession == session else { return }
                self.finish(deliver: true)
            }
        }
    }

    private func finish(deliver: Bool) {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let wasActive = activeSession != nil
        activeSession = nil
        silenceTimer?.invalidate()
        silenceTimer = nil
        if wasActive {
            // 只有真在听才动引擎和音频会话；没在听时 stop 不误杀播报
            if engine.isRunning { engine.stop() }
            engine.inputNode.removeTap(onBus: 0)
            request?.endAudio()
            task?.cancel()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        request = nil
        task = nil
        isListening = false
        level = 0
        if deliver, !delivered {
            // 没听清也交出去（空串），上层数次数决定继续听还是暂停，不卡死
            delivered = true
            onFinal?(text)
        }
    }
}
