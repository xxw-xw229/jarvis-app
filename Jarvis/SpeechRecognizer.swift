import Foundation
import Speech
import AVFoundation

/// 语音输入：苹果系统识别，中文。自己写的封装，不依赖第三方。
@MainActor
final class SpeechRecognizer: ObservableObject {
    @Published var transcript = ""
    @Published var isListening = false
    @Published var errorText: String?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let engine = AVAudioEngine()

    func toggle(onFinal: @escaping (String) -> Void) {
        isListening ? stop() : start(onFinal: onFinal)
    }

    private func start(onFinal: @escaping (String) -> Void) {
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            Task { @MainActor in
                guard let self else { return }
                guard status == .authorized else {
                    self.errorText = "没有语音识别权限，去设置里打开"
                    return
                }
                self.begin(onFinal: onFinal)
            }
        }
    }

    private func begin(onFinal: @escaping (String) -> Void) {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            request = req
            transcript = ""
            errorText = nil

            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                req.append(buffer)
            }
            engine.prepare()
            try engine.start()
            isListening = true

            task = recognizer?.recognitionTask(with: req) { [weak self] result, error in
                Task { @MainActor in
                    guard let self else { return }
                    if let result {
                        self.transcript = result.bestTranscription.formattedString
                        if result.isFinal {
                            let text = self.transcript
                            self.stop()
                            if !text.isEmpty { onFinal(text) }
                        }
                    }
                    if error != nil, self.isListening {
                        let text = self.transcript
                        self.stop()
                        if !text.isEmpty { onFinal(text) }
                    }
                }
            }
        } catch {
            errorText = "麦克风启动失败：\(error.localizedDescription)"
            stop()
        }
    }

    func stop() {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        isListening = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
