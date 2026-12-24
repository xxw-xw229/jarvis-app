import Foundation
import Speech
import AVFoundation

/// 语音输入：苹果系统识别，中文。带音量电平给全息圆环跳动，停顿自动收尾。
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

    func toggle(onFinal: @escaping (String) -> Void) {
        if isListening {
            finish(deliver: true)   // 手动停也把已听到的交出去，第一版会丢话
        } else {
            start(onFinal: onFinal)
        }
    }

    private func start(onFinal: @escaping (String) -> Void) {
        self.onFinal = onFinal
        delivered = false
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            Task { @MainActor in
                guard let self else { return }
                guard status == .authorized else {
                    self.errorText = "先生，没有语音识别权限，去设置里打开。"
                    return
                }
                self.begin()
            }
        }
    }

    private func begin() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker])
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            request = req
            transcript = ""
            errorText = nil
            level = 0

            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                req.append(buffer)
                if let data = buffer.floatChannelData?[0] {
                    var sum: Float = 0
                    let n = Int(buffer.frameLength)
                    for i in stride(from: 0, to: n, by: 16) { sum += data[i] * data[i] }
                    let rms = sqrt(sum / Float(max(n / 16, 1)))
                    let lv = min(max(rms * 6, 0), 1)
                    Task { @MainActor in self?.level = lv }
                }
            }
            engine.prepare()
            try engine.start()
            isListening = true
            armSilenceTimer(seconds: 8)

            task = recognizer?.recognitionTask(with: req) { [weak self] result, error in
                Task { @MainActor in
                    guard let self, self.isListening else { return }
                    if let result {
                        let text = result.bestTranscription.formattedString
                        if text != self.transcript {
                            self.transcript = text
                            self.armSilenceTimer(seconds: 2.2)  // 说完停顿自动收尾
                        }
                        if result.isFinal { self.finish(deliver: true) }
                    }
                    if error != nil { self.finish(deliver: true) }
                }
            }
        } catch {
            errorText = "先生，麦克风启动失败：\(error.localizedDescription)"
            finish(deliver: false)
        }
    }

    private func armSilenceTimer(seconds: TimeInterval) {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.finish(deliver: true) }
        }
    }

    private func finish(deliver: Bool) {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        silenceTimer?.invalidate()
        silenceTimer = nil
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        isListening = false
        level = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if deliver, !delivered {
            // 没听清也交出去（空串），连续对话靠它重新开始听，不卡死
            delivered = true
            onFinal?(text)
        }
    }

    func stop() { finish(deliver: false) }
}
