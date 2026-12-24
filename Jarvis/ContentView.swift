import SwiftUI
import UIKit
import Security
import Combine

struct ChatLine: Identifiable {
    let id = UUID()
    let fromUser: Bool
    let text: String
}

/// 极简界面：只留圆环、状态、最近一问一答。纯语音，没有快捷按钮、没有打字框；
/// 打开软件不问候，直接听，问什么答什么。
///
/// 状态机规矩（防抢听/防卡死）：
/// - thinking 期间（查天气/比价/新闻/搜索/大模型/状态汇报）绝不恢复聆听，
///   中间句「正在查」用 keepThinking 播报，说完也不听；
/// - 设置页打开、确认弹窗出现时暂停连续听，关掉后恢复；
/// - 连续空识别 3 次或识别报错就停连续听并提示，点圆环继续，不无限重启；
/// - workToken 代次号：新指令/点圆环打断/说退下都会让旧异步任务作废，
///   旧结果不播报、不跳转；查价方式开关：内部自己查（默认）查完播报不跳外部，
///   打开手机软件查才跳京东（回来说「打开淘宝」语音切换）；搜索/新闻始终内部查。
struct ContentView: View {
    @StateObject private var speech = SpeechRecognizer()
    @StateObject private var speaker = Speaker()
    @StateObject private var pairing = PairingController()   // 配对拉起操控组件（1.1 spike）
    @State private var lines: [ChatLine] = []
    @State private var pending: JarvisAction?
    @State private var showSettings = false
    @State private var awaitingProduct = false
    @AppStorage("lastPriceKeyword") private var lastPriceKeyword = ""
    @AppStorage("jarvisMemory") private var jarvisMemory = ""   // 记住的偏好，本地存
    @AppStorage("lastTopic") private var lastTopic = ""
    @State private var batteryWarned = false
    @State private var remindedTitles: Set<String> = []
    @AppStorage("modelChannelId") private var modelChannelId = ModelChannel.default.id
    @AppStorage("modelBaseURL") private var modelBaseURL = ModelChannel.default.baseURL
    @AppStorage("modelName") private var modelName = ModelChannel.default.model
    @AppStorage("voiceReply") private var voiceReply = true
    @AppStorage("continuousMode") private var continuousMode = true
    /// 查价方式开关：internal=内部自己查完播报（默认，不跳外部）；
    /// external=打开手机软件查（跳京东搜索，回来说「打开淘宝/拼多多」语音切换）
    @AppStorage("priceCheckMode") private var priceCheckMode = "internal"
    @AppStorage("voiceRate") private var voiceRate = 0.48
    @AppStorage("voicePitch") private var voicePitch = 1.0
    @AppStorage("voiceIdentifier") private var voiceIdentifier = ""
    @State private var continuousActive = true   // 本次打开的连续听开关，说「退下」关
    @State private var modelKey = ""
    @State private var lastHandledText = ""
    @State private var lastHandledAt = Date.distantPast
    @State private var resumeWork: DispatchWorkItem?
    @State private var deferredWork: DispatchWorkItem?   // 语音关时的延迟跳转/回调，可取消
    @State private var speechDone: (() -> Void)?         // 当前播报说完要做的事（比价跳转等）
    @State private var thinking = false                  // 异步查询中，期间不听
    @State private var thinkingText = ""                 // 思考中文案，状态行下显示
    @State private var notice: String?                   // 暂停提示（没听清/识别出错）
    @State private var emptyCount = 0                    // 连续空识别次数
    @State private var workToken = 0                     // 任务代次号，旧任务结果作废
    @State private var runnerStatus = "未检查"             // 操控组件探活结果，只显示不假装能控
    @Environment(\.scenePhase) private var scenePhase

    private let cyan = Color(red: 0.35, green: 0.85, blue: 1.0)
    private let deepBlue = Color(red: 0.02, green: 0.06, blue: 0.14)

    var body: some View {
        // 1.0 彻底重排:GeometryReader 锁死屏幕宽高,所有子视图宽度以屏幕为准,
        // 背景装饰只作 .background 绝不参与布局;设置放底部固定大按钮栏,
        // 对话区给明确剩余高度。0.8/0.9 真机设置被裁、下半屏空白的根治。
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            VStack(spacing: 8) {
                header.frame(width: w - 32)
                hudTopBar.frame(width: w - 32)
                orbSection.frame(width: w - 32, height: 232)
                stateLine
                statusDetail.frame(width: w - 32)
                latestExchange
                    .frame(width: w - 32, height: max(120, h - 520))
                bottomBar.frame(width: w - 32)
            }
            .frame(width: w, height: h, alignment: .top)
            .padding(.top, 6)
        }
        .background(background)
        .preferredColorScheme(.dark)
        .onAppear {
            normalizeModelConfig()
            scheduleResume(delay: 0.4)   // 不问候，打开直接听，问什么答什么
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                // 从京东等软件切回来，连续对话自动接着听（过同一套守卫）
                scheduleResume(delay: 0.8)
            } else {
                pauseListening()
                cancelDeferred()   // 切走就别再被延迟跳转拽去京东
            }
        }
        // 设置页打开暂停听，关闭恢复
        .onChange(of: showSettings) { _, open in
            if open {
                normalizeModelConfig()
                pauseListening()
            } else {
                normalizeModelConfig()   // 关设置时再核一遍，密钥/地址/模型名对齐
                scheduleResume(delay: 0.5)
            }
        }
        // 确认弹窗出现暂停听，关闭恢复
        .onChange(of: pending == nil) { _, isNil in
            if isNil { scheduleResume(delay: 0.5) } else { pauseListening() }
        }
        // 识别报错（没权限/麦克风失败等没交付空串的路径）停连续听并提示
        .onChange(of: speech.errorText) { _, err in
            guard let err, !thinking, !speaker.isSpeaking else { return }
            pauseWithNotice(err)
        }
        // 关语音：停播报；有等播报完的事（比价跳转）改短延迟执行，不卡死
        .onChange(of: voiceReply) { _, on in
            guard !on else { return }
            speaker.stop()
            if let done = speechDone {
                speechDone = nil
                scheduleDeferred(done, delay: 0.6)
            } else if !thinking {
                scheduleResume(delay: 0.5)
            }
        }
        // 主动提醒（前台）：电量低、待办到点，忙就跳过不打断
        .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in
            proactiveCheck()
        }
        .sheet(isPresented: $showSettings) { settingsSheet }
        .confirmationDialog("请您确认，先生", isPresented: Binding(
            get: { pending != nil },
            set: { if !$0 { pending = nil } }
        ), titleVisibility: .visible) {
            Button("好，就这样") {
                let action = pending
                pending = nil
                action?.perform { fail in reply(fail) }
            }
            Button("算了", role: .cancel) { pending = nil; reply("好的，先生，已取消。") }
        } message: {
            Text(pending?.confirmText ?? "")
        }
    }

    // MARK: - 界面

    private var background: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.012, green: 0.035, blue: 0.085),
                                    Color(red: 0.004, green: 0.012, blue: 0.035), .black],
                           startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [cyan.opacity(0.16), cyan.opacity(0.05), .clear],
                           center: UnitPoint(x: 0.5, y: 0.34), startRadius: 10, endRadius: 420)
            ParticleField(cyan: cyan)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    /// 底部固定栏:大按钮「设置」+「朗读」,永远可见可点
    private var bottomBar: some View {
        HStack(spacing: 12) {
            Button { showSettings = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: "gearshape.fill").font(.system(size: 20, weight: .semibold))
                    Text("设置").font(.system(size: 18, weight: .bold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity).frame(height: 56)
                .background(RoundedRectangle(cornerRadius: 14).fill(cyan.opacity(0.35)))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(cyan, lineWidth: 1.5))
                .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("打开设置")
            Button { voiceReply.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: voiceReply ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    Text(voiceReply ? "朗读开" : "朗读关").font(.system(size: 16, weight: .semibold))
                }
                .foregroundStyle(cyan)
                .frame(width: 130, height: 56)
                .background(RoundedRectangle(cornerRadius: 14).fill(.white.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(cyan.opacity(0.6), lineWidth: 1))
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }

    private var header: some View {
        VStack(spacing: 3) {
            Text("J.A.R.V.I.S")
                .font(.system(size: 15, weight: .light, design: .monospaced))
                .foregroundStyle(.white.opacity(0.95)).tracking(5)
            Text("PERSONAL INTELLIGENCE SYSTEM")
                .font(.system(size: 7, weight: .medium, design: .monospaced))
                .foregroundStyle(cyan.opacity(0.5)).tracking(2)
        }
        .frame(height: 44)
        .padding(.top, 8)
    }

    private func headerButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(cyan)
                .frame(width: 44, height: 44)
                .background(Circle().fill(cyan.opacity(0.16)))
                .overlay(Circle().stroke(cyan.opacity(0.65), lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 电影全息界面式数据条：时间/电量/脑子/查价方式，一眼看清系统状态
    private var hudTopBar: some View {
        TimelineView(.periodic(from: .now, by: 20)) { ctx in
            HStack(spacing: 0) {
                hudCell("TIME", timeText(ctx.date))
                hudDivider
                hudCell("POWER", batteryText)
                hudDivider
                hudCell("CORE", modelName.isEmpty ? "—" : shortModel)
                hudDivider
                hudCell("MODE", priceCheckMode == "external" ? "打开软件查" : "内部查")
            }
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 4).fill(.white.opacity(0.03)))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(cyan.opacity(0.22), lineWidth: 0.5))
            .overlay(alignment: .topLeading) { hudTick }
            .overlay(alignment: .topTrailing) { hudTick }
            .overlay(alignment: .bottomLeading) { hudTick }
            .overlay(alignment: .bottomTrailing) { hudTick }
        }
    }
    private var hudTick: some View {
        Rectangle().fill(cyan.opacity(0.8)).frame(width: 7, height: 1)
    }
    private func hudCell(_ label: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(label).font(.system(size: 7, weight: .semibold, design: .monospaced))
                .tracking(2.5).foregroundStyle(cyan.opacity(0.5))
            Text(value).font(.system(size: 12, weight: .light, design: .monospaced))
                .foregroundStyle(.white.opacity(0.88)).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }
    private var hudDivider: some View {
        Rectangle().fill(cyan.opacity(0.15)).frame(width: 0.5, height: 26)
    }
    private func timeText(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f.string(from: d)
    }
    private var batteryText: String {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let l = UIDevice.current.batteryLevel
        return l < 0 ? "—" : "\(Int(l * 100))%"
    }
    private var shortModel: String {
        if modelName.contains("v4-pro") { return "V4-Pro" }
        if modelName.contains("v4-1") { return "V4.1-Flash" }
        if modelName.contains("v4-flash") { return "V4-Flash" }
        if modelName.contains("glm") { return "GLM" }
        if modelName.contains("doubao") { return "豆包" }
        return String(modelName.prefix(10))
    }

    private var orbSection: some View {
        Button { orbTapped() } label: {
            HoloOrb(listening: speech.isListening, speaking: speaker.isSpeaking, thinking: thinking,
                    level: CGFloat(speech.level), cyan: cyan)
                .frame(width: 224, height: 224)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(speech.isListening ? "正在听，点一下暂停" : "点圆环说话")
    }
    private func sideData(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Rectangle().fill(cyan.opacity(0.55)).frame(width: 10, height: 0.5)
                Text(label).font(.system(size: 7, weight: .semibold, design: .monospaced))
                    .tracking(1.8).foregroundStyle(cyan.opacity(0.55))
            }
            Text(value).font(.system(size: 11, weight: .light, design: .monospaced))
                .foregroundStyle(.white.opacity(0.82)).lineLimit(1)
                .padding(.leading, 14)
        }
    }

    /// 点圆环：听的时候点=暂停；思考/播报时点=打断并开始听；待命时点=开始听。
    private func orbTapped() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if speech.isListening {
            continuousActive = false
            pauseListening()
            return
        }
        workToken += 1          // 旧异步任务作废，结果不播报不跳转
        thinking = false
        cancelDeferred()        // 待跳转取消
        speechDone = nil
        speaker.stop()          // 打断播报，不触发回调
        continuousActive = true
        emptyCount = 0
        notice = nil
        startListening()
    }

    // 状态行：聆听/思考中/汇报中/已暂停/待命，一个小圆点加状态字
    private enum JarvisState { case listening, thinking, speaking, paused, standby }
    private var jarvisState: JarvisState {
        if thinking { return .thinking }
        if speaker.isSpeaking { return .speaking }
        if speech.isListening { return .listening }
        if notice != nil || (continuousMode && !continuousActive) { return .paused }
        return .standby
    }
    private var stateLabel: String {
        switch jarvisState {
        case .listening: return "聆听中"
        case .thinking: return "思考中"
        case .speaking: return "汇报中"
        case .paused: return "已暂停"
        case .standby: return "待命"
        }
    }
    private var stateColor: Color {
        switch jarvisState {
        case .listening: return cyan
        case .thinking: return Color(red: 0.65, green: 0.95, blue: 1.0)
        case .speaking: return cyan.opacity(0.85)
        case .paused: return .orange.opacity(0.9)
        case .standby: return .white.opacity(0.45)
        }
    }
    private var statePulsing: Bool {
        jarvisState == .listening || jarvisState == .thinking || jarvisState == .speaking
    }
    private var stateDetail: String {
        switch jarvisState {
        case .listening:
            return speech.transcript.isEmpty ? "请说" : speech.transcript
        case .thinking:
            return thinkingText.isEmpty ? "正在想" : thinkingText
        case .speaking:
            return ""
        case .paused:
            return notice ?? "点圆环继续"
        case .standby:
            return continuousMode && continuousActive ? "马上接着听" : "点圆环说话"
        }
    }

    private var stateLine: some View {
        HStack(spacing: 9) {
            Rectangle().fill(cyan.opacity(0.35)).frame(width: 26, height: 0.5)
            Circle().fill(stateColor).frame(width: 5, height: 5)
                .shadow(color: stateColor, radius: statePulsing ? 7 : 2)
                .opacity(statePulsing ? 1 : 0.8)
            Text(stateLabel)
                .font(.system(size: 13, weight: .light, design: .monospaced))
                .tracking(6)
                .foregroundStyle(stateColor)
            Rectangle().fill(cyan.opacity(0.35)).frame(width: 26, height: 0.5)
        }
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background(Capsule().fill(.white.opacity(0.03)))
        .overlay(Capsule().stroke(cyan.opacity(0.20), lineWidth: 0.5))
        .animation(.easeInOut(duration: 0.3), value: stateLabel)
    }

    private var statusDetail: some View {
        Text(stateDetail)
            .font(.footnote)
            .foregroundStyle(jarvisState == .listening && !speech.transcript.isEmpty
                             ? cyan.opacity(0.95) : .white.opacity(0.42))
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .frame(minHeight: 18)
            .animation(.easeInOut(duration: 0.25), value: stateDetail)
    }

    /// 对话完整显示：全部问答都在下面，文字不截断、自动滚到最新一句，
    /// 长答复上下滑着看全。主界面仍无按钮无打字框。
    private var latestExchange: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Rectangle().fill(cyan.opacity(0.7)).frame(width: 18, height: 1)
                Text("LOG").font(.system(size: 7, weight: .semibold, design: .monospaced)).tracking(3).foregroundStyle(cyan.opacity(0.55))
                Rectangle().fill(cyan.opacity(0.18)).frame(height: 0.5)
            }
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 12) {
                        if lines.isEmpty {
                            Text("先生，直接跟我说话就行。")
                                .font(.subheadline).foregroundStyle(.white.opacity(0.4))
                                .padding(.top, 10)
                        }
                        ForEach(lines) { line in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(line.fromUser ? "先生" : "贾维斯")
                                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                    .tracking(2)
                                    .foregroundStyle(line.fromUser ? .white.opacity(0.35) : cyan.opacity(0.7))
                                Text(line.text)
                                    .font(.system(size: line.fromUser ? 15 : 17))
                                    .lineSpacing(5)
                                    .foregroundStyle(line.fromUser ? .white.opacity(0.55) : .white.opacity(0.96))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(line.id)
                        }
                    }
                    .padding(.vertical, 12)
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: lines.count) { _, _ in
                    if let last = lines.last {
                        withAnimation(.easeOut(duration: 0.3)) { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 6).fill(.white.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(cyan.opacity(0.22), lineWidth: 0.5))
    }

    private var bottomHint: some View {
        Text(speech.isListening ? "说「退下」我停" : "点圆环说话")
            .font(.caption2)
            .tracking(2)
            .foregroundStyle(.white.opacity(0.28))
    }

    // MARK: - 大模型配置对齐（修 0.4 真机 bug）

    /// 0.4 真机：设置页显示「已填密钥」却仍提示填密钥。根因是旧版本把空的
    /// 接口地址/模型名存进了 AppStorage，覆盖了预置默认值，isConfigured 因此为假，
    /// 误报成没填密钥。这里每次打开/关设置/调用前都对齐：
    /// 预置通道的空地址/空模型名自动补回预置值；密钥去空白；
    /// 状态里没密钥就从钥匙串按当前通道读（读不到再读旧版默认账户并迁移）。
    private func normalizeModelConfig() {
        if ModelChannel.presets.first(where: { $0.id == modelChannelId }) == nil {
            modelChannelId = ModelChannel.default.id
        }
        if let ch = ModelChannel.presets.first(where: { $0.id == modelChannelId }), ch.id != "custom" {
            if modelBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                modelBaseURL = ch.baseURL
            }
            if modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                modelName = ch.model
            }
        }
        modelBaseURL = modelBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        modelName = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        modelKey = modelKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if modelKey.isEmpty {
            if let saved = KeychainStore.load(account: modelChannelId), !saved.isEmpty {
                modelKey = saved
            } else if let legacy = KeychainStore.load(), !legacy.isEmpty {
                modelKey = legacy
                KeychainStore.save(legacy, account: modelChannelId)   // 旧账户迁移到当前通道
            }
        }
    }

    /// 对齐后造客户端：保存通道与读取通道永远是同一个 modelChannelId。
    private func makeModelClient() -> ModelClient {
        normalizeModelConfig()
        return ModelClient(baseURL: modelBaseURL, apiKey: modelKey, model: modelName)
    }

    private var modelConfigStatus: String {
        let key = modelKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            return "还没填密钥：填上火山方舟的密钥，闲聊问答就全走 DeepSeek-V4-Pro 正式版免费额度。"
        }
        if modelBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "已填密钥，但接口地址/模型名是空的：选预置通道会自动补上，自定义通道请把两栏填满。"
        }
        return "已填密钥：闲聊、问答、听不懂的指令全走大模型。当前模型 \(modelName)，对不上会自动换着试，试通了记住，不用您改。"
    }

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("管家朗读回复", isOn: $voiceReply)
                    Toggle("连续对话（答完自动接着听，说「退下」停）", isOn: $continuousMode)
                        .onChange(of: continuousMode) { _, on in
                            continuousActive = on
                            if !on { pauseListening() }
                            // 打开时等设置页关闭再恢复听（showSettings 的 onChange 管）
                        }
                } header: {
                    Text("语音回复").foregroundStyle(cyan).font(.caption.weight(.semibold)).tracking(2)
                }
                .listRowBackground(Color.white.opacity(0.05))
                Section {
                    Picker("声音", selection: $voiceIdentifier) {
                        Text("自动选最自然的（当前：\(Speaker.bestVoiceDescription)）").tag("")
                        ForEach(Speaker.chineseVoices(), id: \.identifier) { v in
                            Text("\(v.name) · \(v.language)").tag(v.identifier)
                        }
                    }
                    HStack {
                        Text("语速").font(.subheadline)
                        Slider(value: $voiceRate, in: 0.38...0.60)
                        Text(voiceRate < 0.46 ? "慢" : (voiceRate > 0.52 ? "快" : "自然"))
                            .font(.footnote).foregroundStyle(.white.opacity(0.55)).frame(width: 32)
                    }
                    HStack {
                        Text("音调").font(.subheadline)
                        Slider(value: $voicePitch, in: 0.85...1.15)
                        Text(voicePitch < 0.95 ? "低沉" : (voicePitch > 1.05 ? "明亮" : "自然"))
                            .font(.footnote).foregroundStyle(.white.opacity(0.55)).frame(width: 32)
                    }
                    Button("试听一句") {
                        speaker.speak("先生，我是贾维斯。以后就用这个声音陪您说话，听着还顺耳吗？")
                    }
                    Text("想要更像真人的声音：去手机「设置 → 辅助功能 → 朗读内容 → 声音」下载中文高级版音色，下载完贾维斯会自动优先用它。")
                        .font(.footnote).foregroundStyle(.white.opacity(0.55))
                } header: {
                    Text("声音（选最自然的中文音色）").foregroundStyle(cyan).font(.caption.weight(.semibold)).tracking(2)
                }
                .listRowBackground(Color.white.opacity(0.05))
                Section {
                    Picker("查价方式", selection: $priceCheckMode) {
                        Text("内部自己查").tag("internal")
                        Text("打开手机软件查").tag("external")
                    }
                    .pickerStyle(.segmented)
                    Text(priceCheckMode == "external"
                         ? "说「帮我比价耳机」，我直接打开京东搜索耳机；回贾维斯说「打开淘宝」或「打开拼多多」切换看。只打开看价，下单付款您本人确认。"
                         : "说「帮我比价耳机」，我在贾维斯内部查完直接告诉您哪家便宜，不打开京东、淘宝、拼多多，不用来回切软件。")
                        .font(.footnote).foregroundStyle(.white.opacity(0.55))
                } header: {
                    Text("查价方式").foregroundStyle(cyan).font(.caption.weight(.semibold)).tracking(2)
                }
                .listRowBackground(Color.white.opacity(0.05))
                Section {
                    Picker("通道", selection: $modelChannelId) {
                        ForEach(ModelChannel.presets) { ch in
                            Text(ch.name).tag(ch.id)
                        }
                    }
                    .onChange(of: modelChannelId) { oldId, id in
                        if let ch = ModelChannel.presets.first(where: { $0.id == id }), id != "custom" {
                            modelBaseURL = ch.baseURL
                            modelName = ch.model
                        }
                        if let saved = KeychainStore.load(account: id), !saved.isEmpty {
                            modelKey = saved
                        } else if oldId.hasPrefix("ark-"), id.hasPrefix("ark-"),
                                  !modelKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            // 方舟两个通道共用同一把密钥，切换时带过去并存到新通道
                            KeychainStore.save(modelKey, account: id)
                        } else {
                            modelKey = ""
                        }
                        normalizeModelConfig()
                    }
                    if let ch = ModelChannel.presets.first(where: { $0.id == modelChannelId }) {
                        Text(ch.note).font(.footnote).foregroundStyle(.white.opacity(0.55))
                    }
                    SecureField("密钥（只填这一次，存本机，不发聊天）", text: $modelKey)
                        .foregroundStyle(.white)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onChange(of: modelKey) { _, v in
                            // 输入框变空（全选删除待重填、切换通道时程序赋值）不存：
                            // 空值绝不覆盖/删除钥匙串里已有密钥，填入新密钥才更新。
                            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            KeychainStore.save(trimmed, account: modelChannelId)
                        }
                    TextField("接口地址", text: $modelBaseURL).autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .foregroundStyle(.white)
                    TextField("模型名", text: $modelName).autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .foregroundStyle(.white)
                    Text(modelConfigStatus)
                        .font(.footnote).foregroundStyle(.white.opacity(0.55))
                } header: {
                    Text("大模型通道（一键选，只填一次密钥）").foregroundStyle(cyan).font(.caption.weight(.semibold)).tracking(2)
                }
                .listRowBackground(Color.white.opacity(0.05))
                Section {
                    if jarvisMemory.isEmpty {
                        Text("还没记住什么。跟我说「记住……」我就存下来，以后照着来。")
                            .font(.footnote).foregroundStyle(.white.opacity(0.55))
                    } else {
                        Text(jarvisMemory).font(.footnote).foregroundStyle(.white.opacity(0.8))
                        Button("清空记忆", role: .destructive) { jarvisMemory = "" }
                    }
                    if !lastPriceKeyword.isEmpty {
                        HStack {
                            Text("上次比价：\(lastPriceKeyword)").font(.footnote)
                            Spacer()
                            Button("清除") { lastPriceKeyword = "" }.font(.footnote)
                        }
                    }
                    if !lastTopic.isEmpty {
                        HStack {
                            Text("上次话题：\(lastTopic)").font(.footnote)
                            Spacer()
                            Button("清除") { lastTopic = "" }.font(.footnote)
                        }
                    }
                } header: {
                    Text("记忆").foregroundStyle(cyan).font(.caption.weight(.semibold)).tracking(2)
                }
                .listRowBackground(Color.white.opacity(0.05))
                pairingSection
                Section {
                    Text("能干的都在：聊天问答、查天气、内部比价、查新闻搜索、提醒备忘、记住偏好、打开软件、微信复制打开、导航、打电话发短信先确认、运行快捷指令、状态汇报。主界面只留圆环和对话，功能没丢。")
                        .font(.footnote).foregroundStyle(.white.opacity(0.55))
                    Text("贾维斯 1.2（配对修复）· 脑子 DeepSeek-V4-Pro 正式版 · 付款、Face ID、验证码永远由您本人确认，贾维斯不自动付。发送短信、打电话也会先请您确认。")
                        .font(.footnote).foregroundStyle(.white.opacity(0.55))
                }
                .listRowBackground(Color.white.opacity(0.05))
            }
            .scrollContentBackground(.hidden)
            .background {
                LinearGradient(colors: [deepBlue, .black, Color(red: 0.0, green: 0.10, blue: 0.20)],
                               startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
            }
            .tint(cyan)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        normalizeModelConfig()
                        showSettings = false
                    }.foregroundStyle(cyan)
                }
            }
        }
        .preferredColorScheme(.dark)
    }


    /// 控制屏幕（1.2）：开始配对/连接按钮、配对码、原始报错原样显示。
    /// 配对没走完之前不假装能控；失败分类（配对/回环/镜像/拉起/令牌）+ 原始日志可复制。
    private var pairingSection: some View {
        Section {
            HStack {
                Text("操控组件 JarvisRunner").font(.subheadline)
                Spacer()
                Text(runnerStatus).font(.footnote).foregroundStyle(.white.opacity(0.6))
            }
            HStack {
                Text("配对状态").font(.subheadline)
                Spacer()
                Text(pairing.stageText).font(.footnote).foregroundStyle(cyan)
            }
            if let pin = pairing.pinText {
                Text("配对码：\(pin)")
                    .font(.system(size: 28, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                Text("去手机「设置 → 隐私与安全性 → 开发者模式」，点「与贾维斯配对」，输入这个码。")
                    .font(.footnote).foregroundStyle(.white.opacity(0.55))
            }
            if !pairing.detail.isEmpty {
                Text(pairing.detail).font(.footnote).foregroundStyle(.white.opacity(0.75))
            }
            Button(pairing.isPaired ? "重新配对" : "开始配对") { pairing.startPairing() }
                .disabled(pairing.busy)
            Button("连接操控组件") { pairing.connect() }
                .disabled(pairing.busy || !pairing.isPaired)
            HStack {
                Button("停止") { pairing.stop() }
                Spacer()
                Button("检查是否在线") { checkRunner() }
            }
            if pairing.isPaired {
                Button("删除配对（重新来）", role: .destructive) { pairing.deletePairing() }
                    .disabled(pairing.busy)
            }
            if !pairing.rawLog.isEmpty {
                Text(pairing.rawLog.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.65))
                    .textSelection(.enabled)
                Button("清空日志") { pairing.clearLog() }.font(.footnote)
            }
            Text("操控组件是单独的测试通道程序（看屏幕、点按、打字），没有界面，不要点它的桌面图标，点开闪退是正常的；它要由贾维斯配对后拉起。配对前：连 Wi-Fi、本地网络打开、VPN 和 WireGuard 的 Loopback 先关、关掉 a-Shell；配对成功后点连接时再开 Loopback。配对和连接没走完之前贾维斯还不能控制屏幕，这里只如实显示状态和原始报错，不假装能控。付款、Face ID、验证码永远本人确认。")
                .font(.footnote).foregroundStyle(.white.opacity(0.55))
        } header: {
            Text("控制屏幕（操控组件）").foregroundStyle(cyan).font(.caption.weight(.semibold)).tracking(2)
        }
        .listRowBackground(Color.white.opacity(0.05))
    }

    /// 只探活：问本机操控组件在不在，不发任何点按/打字指令。
    private func checkRunner() {
        guard runnerStatus != "检查中…" else { return }
        runnerStatus = "检查中…"
        Task { @MainActor in
            let ok = await RunnerClient.ping()
            runnerStatus = ok ? "在线" : "未连接"
        }
    }

    // MARK: - 聆听调度

    /// 暂停连续听：停聆听 + 取消待恢复。设置/弹窗/切后台都走这里。
    private func pauseListening() {
        resumeWork?.cancel()
        speech.stop()
    }

    /// 停连续听并在状态行提示，点圆环继续（没听清上限/识别报错）。
    private func pauseWithNotice(_ text: String) {
        continuousActive = false
        notice = text
        pauseListening()
    }

    private func startListening() {
        guard scenePhase == .active, pending == nil, !showSettings,
              !thinking, !speaker.isSpeaking, !speech.isListening else { return }
        resumeWork?.cancel()
        notice = nil
        speech.start { text in handleRecognized(text) }
    }

    /// 连续对话：答完自动继续听下一句。思考/播报/弹窗/设置/后台时绝不听，
    /// 到点再验一遍守卫。前台才行，后台偷听唤醒苹果不允许。
    private func scheduleResume(delay: TimeInterval) {
        resumeWork?.cancel()
        guard continuousMode, continuousActive else { return }
        let work = DispatchWorkItem {
            guard continuousMode, continuousActive, !thinking, pending == nil,
                  !showSettings,
                  !speech.isListening, !speaker.isSpeaking, scenePhase == .active else { return }
            startListening()
        }
        resumeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// 语音关时等播报完的事改走短延迟，可取消（新指令/打断/退下/切后台都取消）。
    private func scheduleDeferred(_ action: @escaping () -> Void, delay: TimeInterval) {
        deferredWork?.cancel()
        let work = DispatchWorkItem {
            deferredWork = nil
            action()
        }
        deferredWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelDeferred() {
        deferredWork?.cancel()
        deferredWork = nil
    }

    /// 识别结果入口：空识别计数上限 3 次，报错停下提示，真指令清零。
    private func handleRecognized(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            if let err = speech.errorText {
                pauseWithNotice(err)
                return
            }
            emptyCount += 1
            if emptyCount >= 3 {
                pauseWithNotice("没听清，已暂停，点圆环继续")
            } else {
                scheduleResume(delay: 0.4)
            }
            return
        }
        handle(text)
    }

    private func appendLine(_ line: ChatLine) {
        withAnimation(.easeOut(duration: 0.25)) {
            lines.append(line)
            if lines.count > 80 { lines.removeFirst(lines.count - 80) }
        }
    }

    /// 回复：播报前先停聆听、取消待恢复，防自己听自己。
    /// - keepThinking：中间句「正在查」，说完不恢复听，等最终结果；
    /// - onDone：播报真说完才做（状态汇报接力等）；语音关时改短延迟、可取消；
    /// - 都没有：说完自动接着听（连续对话）。
    /// 和上一条回复一模一样不刷屏，但播报照走（Speaker 去重也会回调 onDone，不卡死）。
    private func reply(_ text: String, speakText: String? = nil,
                       keepThinking: Bool = false, onDone: (() -> Void)? = nil) {
        speech.stop()
        resumeWork?.cancel()
        cancelDeferred()
        if lines.last?.fromUser != false || lines.last?.text != text {
            appendLine(ChatLine(fromUser: false, text: text))
        }
        speechDone = onDone
        if voiceReply {
            speaker.speak(speakText ?? text) {
                let done = speechDone
                speechDone = nil
                if let done {
                    done()
                } else if !keepThinking {
                    scheduleResume(delay: 0.5)
                }
            }
        } else if let onDone {
            speechDone = nil
            scheduleDeferred(onDone, delay: 0.6)
        } else if !keepThinking {
            scheduleResume(delay: 0.5)
        }
    }

    private func isStopCommand(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: CharacterSet(charactersIn: "，。,.！! 　"))
        return ["退下", "休息", "休息吧", "你休息", "你退下", "停下", "不用听了", "闭嘴", "没事了", "好了退下"]
            .contains(t) || t.hasPrefix("退下") || t.hasSuffix("退下")
    }

    private func handle(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // 指令去重：同一句短时间内重复送达（识别/连点）只办一次
        if text == lastHandledText, Date().timeIntervalSince(lastHandledAt) < 10 {
            scheduleResume(delay: 0.5)
            return
        }
        lastHandledText = text
        lastHandledAt = Date()
        // 新指令：旧任务作废、待跳转取消、等播报完的事作废
        workToken += 1
        let token = workToken
        cancelDeferred()
        speechDone = nil
        emptyCount = 0
        if notice != nil {
            notice = nil
            if continuousMode { continuousActive = true }   // 被动暂停后有真指令，恢复连续听
        }
        thinking = false
        thinkingText = ""
        appendLine(ChatLine(fromUser: true, text: text))

        if isStopCommand(text) {
            continuousActive = false
            awaitingProduct = false
            reply("好的，先生，我退下了。点圆环随时叫我。")
            return
        }

        // 查价方式也能口头切：「查价方式改成打开软件查」「查价方式改回内部查」
        if text.contains("查价方式") || text.contains("比价方式") {
            if text.contains("打开") || text.contains("软件") || text.contains("外部") {
                priceCheckMode = "external"
                reply("好的，先生。查价方式已切到打开手机软件查：以后比价我直接打开京东搜索，回来说「打开淘宝」切换。设置里也能改回来。")
            } else if text.contains("内部") || text.contains("自己查") {
                priceCheckMode = "internal"
                reply("好的，先生。查价方式已切回内部自己查：以后比价我在内部查完直接告诉您，不打开外部软件。")
            } else {
                reply(priceCheckMode == "external"
                      ? "先生，现在查价方式是打开手机软件查。说「查价方式改回内部查」就能切回去，设置里也有开关。"
                      : "先生，现在查价方式是内部自己查。说「查价方式改成打开软件查」就能切换，设置里也有开关。")
            }
            return
        }

        // 比过价后语音切家：「打开淘宝」「去拼多多看看」直接搜上次商品（界面没按钮了）
        if !lastPriceKeyword.isEmpty,
           let site = PriceSites.allCases.first(where: { text.contains($0.rawValue) }),
           ["打开", "去", "看", "搜", "切换"].contains(where: { text.contains($0) }),
           !text.contains("比价") {
            let kw = lastPriceKeyword
            reply("好的，先生，正在打开\(site.rawValue)搜索「\(kw)」。",
                  speakText: "好的，先生，正在打开\(site.rawValue)。",
                  onDone: { guard token == workToken else { return }; site.openSearch(kw) })
            return
        }

        let action = JarvisBrain.parse(text, lastKeyword: lastPriceKeyword, awaitingProduct: awaitingProduct)
        awaitingProduct = false

        switch action {
        case .replyOnly(let t) where t == "__UNKNOWN__":
            askModel(text, token: token)
        case .priceAsk:
            awaitingProduct = true
            reply(action.confirmText)
        case .priceFollowUp:
            reply(action.confirmText)
        case .priceCompare(let kw):
            lastPriceKeyword = kw
            if priceCheckMode == "external" {
                // 打开手机软件查：一句话说完播报就跳京东搜索，不用先生再点；
                // 回贾维斯后说「打开淘宝/拼多多」语音切换。播报真结束才跳，新指令可取消
                reply("好的，先生。按您选的打开软件查，正在打开京东搜索「\(kw)」；看完回贾维斯，说「打开淘宝」切换。只看价，下单付款您本人确认。",
                      speakText: "好的，先生，正在打开京东搜索\(kw)。",
                      onDone: {
                          guard token == workToken else { return }
                          PriceSites.jd.openSearch(kw)
                      })
            } else {
                // 内部自己查（默认）：内部查完直接播报结论，绝不跳京东等外部软件，
                // 一句话自主完成，不用来回切；明确说「打开京东」才打开
                thinking = true
                thinkingText = "正在内部查「\(kw)」的价格…"
                reply("好的，先生。我在内部查「\(kw)」三家的价格，查完直接告诉您，不打开外部软件。",
                      speakText: "好的，先生，正在内部查\(kw)的价格。", keepThinking: true)
                Task {
                    let (brief, _) = await SearchService.priceBriefing(keyword: kw)
                    guard token == workToken else { return }   // 旧任务不播报不跳转
                    thinking = false
                    reply(brief)
                }
            }
        case .weather(let city):
            thinking = true
            thinkingText = city.isEmpty ? "正在查天气…" : "正在查\(city)天气…"
            reply(action.confirmText, speakText: "好的，先生，正在查天气。", keepThinking: true)
            Task {
                do {
                    let report = try await WeatherService.report(city: city)
                    guard token == workToken else { return }
                    thinking = false
                    reply(report)
                } catch {
                    guard token == workToken else { return }
                    thinking = false
                    reply(error.localizedDescription)
                }
            }
        case .news(let topic):
            lastTopic = topic
            thinking = true
            thinkingText = "正在查\(topic)…"
            reply(action.confirmText, speakText: "好的，先生，正在查。", keepThinking: true)
            Task { await searchAndBrief(query: "\(topic) 新闻", topic: topic, token: token) }
        case .webSearch(let kw):
            lastTopic = kw
            thinking = true
            thinkingText = "正在查\(kw)…"
            reply(action.confirmText, speakText: "好的，先生，正在查。", keepThinking: true)
            Task { await searchAndBrief(query: kw, topic: kw, token: token) }
        case .statusReport:
            thinking = true
            thinkingText = "正在汇总状态…"
            Task { await fullStatusReport(token: token) }
        case .remember(let body):
            let items = jarvisMemory.split(separator: "\n").map(String.init)
            if !items.contains(body) {
                jarvisMemory = (items + [body]).suffix(30).joined(separator: "\n")
            }
            reply(action.confirmText)
        case .recallMemory:
            var s = jarvisMemory.isEmpty ? "先生，您还没让我记什么。说「记住……」我就存下来。" : "先生，我记着：\(jarvisMemory.replacingOccurrences(of: "\n", with: "；"))。"
            if !lastPriceKeyword.isEmpty { s += "上次比价的是「\(lastPriceKeyword)」。" }
            if !lastTopic.isEmpty { s += "上次聊的话题是「\(lastTopic)」。" }
            reply(s)
        default:
            reply(action.confirmText)
            if action.needsConfirm {
                pending = action   // 弹窗出现自动暂停听（onChange 管）
            } else {
                action.perform { fail in reply(fail) }
            }
        }
    }

    /// 搜索/新闻：内部自己查、自己总结播报；查不到如实说，绝不自动打开网页/外部软件。
    private func searchAndBrief(query: String, topic: String, token: Int) async {
        let hits = await SearchService.search(query)
        guard token == workToken else { return }
        guard !hits.isEmpty else {
            thinking = false
            reply("先生，「\(topic)」我在内部没查到可靠结果，不敢瞎报。您可以换个说法让我再查，或明确说「打开浏览器」我再打开。")
            return
        }
        // 接了大模型就让它总结，没接就本地拼标题摘要，都不编造
        let client = makeModelClient()
        if client.isConfigured {
            let material = hits.prefix(5).map { "标题：\($0.title)\n摘要：\($0.snippet)" }.joined(separator: "\n---\n")
            let prompt = "根据下面查到的公开结果，用管家口吻简短总结「\(topic)」给先生听，不超过150字，只用材料里的事实，不编造：\n\(material)"
            if let result = try? await client.askResolved(prompt) {
                if result.modelUsed != modelName { modelName = result.modelUsed }   // 试通的模型记住
                guard token == workToken else { return }
                let summary = result.answer
                thinking = false
                reply(summary)
                return
            }
            guard token == workToken else { return }
        }
        thinking = false
        reply(SearchService.briefing(topic: topic, hits: hits))
    }

    /// 状态监测汇报：先立即播时间电量，天气约 6 秒超时竞速（超时/失败跳过），
    /// 待办随后报；两段播报接力，不互相打断、不卡死。
    private func fullStatusReport(token: Int) async {
        let box = StatusSpeechBox()
        reply(JarvisBrain.statusReport(), keepThinking: true, onDone: {
            box.speechDone = true
            if let final = box.finalText, token == workToken {
                thinking = false
                reply(final)
            }
        })
        async let todosTask = ReminderMaker.upcoming(allowRequest: true)
        let weather = await weatherWithTimeout(seconds: 6)
        let todos = await todosTask
        guard token == workToken else { return }
        var s = ""
        if let weather {
            s += weather.replacingOccurrences(of: "先生，", with: "")
        }
        if todos.isEmpty {
            s += "待办清空，先生可以安心摸鱼。"
        } else {
            s += "待办\(todos.count)件，最近的是「\(todos[0].0)」"
            if let due = todos[0].1 {
                let f = DateFormatter()
                f.locale = Locale(identifier: "zh_CN")
                f.dateFormat = "M月d日 HH:mm"
                s += "，\(f.string(from: due))到期"
            }
            s += "。"
        }
        box.finalText = s
        if box.speechDone {
            thinking = false
            reply(s)
        }
        // 第一段还没播完就等它的 onDone 接力播第二段
    }

    /// 天气超时竞速：先到先得，超时返回 nil 跳过；慢的那路结果直接丢弃，不阻塞汇报。
    private func weatherWithTimeout(seconds: TimeInterval) async -> String? {
        await withCheckedContinuation { cont in
            let gate = OnceGate()
            Task {
                let result = try? await WeatherService.report(city: "")
                if gate.claim() { cont.resume(returning: result) }
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                if gate.claim() { cont.resume(returning: nil) }
            }
        }
    }

    /// 主动提醒忙碌守卫：只挡思考/播报/弹窗/设置。
    /// 空闲聆听不挡——reply 播报前会先停聆听，说完自动接着听，提醒照常报。
    private var busyForProactive: Bool {
        thinking || speaker.isSpeaking || pending != nil || showSettings
    }

    /// 主动提醒：电量低、待办到点（前台播报，各提醒一次；忙就跳过且不标记已提醒）。
    private func proactiveCheck() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let level = UIDevice.current.batteryLevel
        if level > 0.3 { batteryWarned = false }
        guard scenePhase == .active, !busyForProactive else { return }
        if level >= 0, level <= 0.2, !batteryWarned {
            batteryWarned = true
            reply("先生，电量只剩\(Int(level * 100))%了，建议插上充电，免得我中途下线。")
            return
        }
        Task {
            let todos = await ReminderMaker.upcoming(allowRequest: false)
            // 等待期间变忙了就跳过，不标记已提醒，下轮再报
            guard scenePhase == .active, !busyForProactive else { return }
            let soon = todos.filter { item in
                guard let due = item.1 else { return false }
                return due.timeIntervalSinceNow <= 600 && !remindedTitles.contains(item.0)
            }
            if let first = soon.first {
                remindedTitles.insert(first.0)
                reply("先生，提醒一下：「\(first.0)」到点了。")
            }
        }
    }

    /// 闲聊/问答/听不懂：全走大模型（默认火山方舟 DeepSeek-V4-Pro 正式版免费额度），带上下文。
    private func askModel(_ text: String, token: Int) {
        let client = makeModelClient()   // 调用前对齐配置，预置通道空地址/模型名自动补回
        guard client.isConfigured else {
            if client.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                reply("先生，这句要大模型来答。去右上角设置，通道已选好火山方舟 DeepSeek-V4-Pro 正式版，只填一次密钥就行，填完所有问答都走它。")
            } else {
                reply("先生，密钥在，但接口地址或模型名是空的。去右上角设置选火山方舟 DeepSeek-V4-Pro 正式版通道，会自动补上；自定义通道请把两栏填满。")
            }
            return
        }
        let history = lines.dropLast().suffix(12).map { ($0.fromUser, $0.text) }
        thinking = true
        thinkingText = "正在想…"
        let fillers = ["嗯，我想想。", "稍等，先生。", "我看看啊。", "好，我琢磨一下。"]
        reply(fillers[Calendar.current.component(.second, from: Date()) % fillers.count],
              keepThinking: true)
        Task {
            do {
                let result = try await client.askResolved(text, history: Array(history), memory: jarvisMemory)
                if result.modelUsed != modelName { modelName = result.modelUsed }   // 试通的模型记住，下次直接用
                guard token == workToken else { return }
                thinking = false
                reply(result.answer)
            } catch {
                guard token == workToken else { return }
                thinking = false
                reply(error.localizedDescription)
            }
        }
    }
}

/// 状态汇报两段播报的接力盒：第一段播完和第二段备好谁后到谁触发。
private final class StatusSpeechBox {
    var speechDone = false
    var finalText: String?
}

/// 超时竞速的单次放行门：先到的一路 resume，后到的丢弃。
private final class OnceGate: @unchecked Sendable {
    private var claimed = false
    private let lock = NSLock()
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

/// 电影级 3D 全息核心（0.8 大厂级重做）：
/// 纵深分五层——背后辉光、刻度/分段弧环、倾斜的陀螺轨道环（椭圆透视+卫星点）、
/// 声波柱环、立体球核（偏心高光+边缘暗部+轮廓光）。各层不同转速/方向，
/// 听话时声波柱和球核随音量涨，思考/汇报呼吸。纯 SwiftUI 绘制，无图片素材。
struct HoloOrb: View {
    let listening: Bool
    let speaking: Bool
    let thinking: Bool
    let level: CGFloat
    let cyan: Color

    private var glow: Color {
        thinking ? Color(red: 0.65, green: 0.95, blue: 1.0) : cyan
    }
    private var active: Bool { listening || speaking || thinking }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            GeometryReader { geo in
                let s = min(geo.size.width, geo.size.height)
                let breathe = 0.5 + 0.5 * sin(t * 2.4)
                ZStack {
                    // ① 背后辉光：纵深最远层，忙时更亮
                    Circle().fill(glow.opacity(active ? 0.20 : 0.11))
                        .blur(radius: s * 0.17)
                        .scaleEffect(0.94 + breathe * 0.10)
                    Circle().fill(glow.opacity(0.10))
                        .frame(width: s * 0.72, height: s * 0.72)
                        .blur(radius: s * 0.10)

                    // ② 最外发丝圈 + 四个方位刻度数字（装饰细节）
                    Circle().stroke(glow.opacity(0.20), lineWidth: 0.5)
                    ForEach(0..<4, id: \.self) { i in
                        Text(["000", "090", "180", "270"][i])
                            .font(.system(size: 7, weight: .medium, design: .monospaced))
                            .tracking(1)
                            .foregroundStyle(glow.opacity(0.45))
                            .offset(y: -(s / 2 - 1))
                            .rotationEffect(.degrees(Double(i) * 90))
                    }

                    // ③ 刻度环：120 格细密刻度，长短交替，极慢反转
                    ForEach(0..<120, id: \.self) { i in
                        Rectangle()
                            .fill(glow.opacity(i % 10 == 0 ? 0.85 : (i % 5 == 0 ? 0.45 : 0.18)))
                            .frame(width: i % 10 == 0 ? 1.6 : 0.8,
                                   height: i % 10 == 0 ? s * 0.040 : s * 0.020)
                            .offset(y: -(s / 2 - s * 0.040))
                            .rotationEffect(.degrees(Double(i) * 3))
                    }
                    .rotationEffect(.degrees(-t * 3))

                    // ④ 三段主亮弧（粗细渐变感：主弧+伴随细弧），慢转带辉光
                    ForEach(0..<3, id: \.self) { i in
                        Circle().trim(from: 0, to: 0.19)
                            .stroke(glow, style: StrokeStyle(lineWidth: 3.2, lineCap: .round))
                            .rotationEffect(.degrees(Double(i) * 120 + t * 9))
                            .shadow(color: glow, radius: 10)
                            .padding(s * 0.082)
                        Circle().trim(from: 0, to: 0.13)
                            .stroke(glow.opacity(0.45), style: StrokeStyle(lineWidth: 1, lineCap: .round))
                            .rotationEffect(.degrees(Double(i) * 120 + 26 + t * 9))
                            .padding(s * 0.082)
                    }

                    // ⑤ 分段虚线环 + 数据点环，反向转
                    Circle().stroke(glow.opacity(0.38),
                                    style: StrokeStyle(lineWidth: s * 0.016, dash: [s * 0.045, s * 0.026]))
                        .padding(s * 0.145)
                        .rotationEffect(.degrees(-t * 6))
                    Circle().stroke(glow.opacity(0.55),
                                    style: StrokeStyle(lineWidth: 2.4, lineCap: .round, dash: [0.1, s * 0.052]))
                        .padding(s * 0.185)
                        .rotationEffect(.degrees(t * 5))

                    // ⑥ 3D 陀螺轨道环：椭圆透视倾斜摆动，带卫星光点绕行
                    orbitalRing(s: s, t: t, tilt: 24, speed: 0.55, opacity: 0.55, dash: false)
                    orbitalRing(s: s, t: t, tilt: -38, speed: -0.42, opacity: 0.38, dash: true)
                    orbitalRing(s: s, t: t, tilt: 68, speed: 0.30, opacity: 0.26, dash: false)

                    // ⑦ 声波柱环：48 根细柱，听话随音量起伏，平时微呼吸
                    ForEach(0..<48, id: \.self) { i in
                        let wave = 0.5 + 0.5 * sin(t * 3.2 + Double(i) * 0.65)
                        let h = s * (0.016 + (listening ? Double(level) * 0.055 * wave
                                              : (active ? 0.014 * wave : 0.006 * wave)))
                        Capsule().fill(glow.opacity(listening ? 0.9 : 0.45))
                            .frame(width: 1.6, height: CGFloat(h))
                            .offset(y: -(s * 0.285))
                            .rotationEffect(.degrees(Double(i) * 7.5))
                    }

                    // ⑧ 内圈发丝线 + 两段内弧
                    Circle().stroke(glow.opacity(0.32), lineWidth: 0.5).padding(s * 0.225)
                    ForEach(0..<2, id: \.self) { i in
                        Circle().trim(from: 0, to: 0.26)
                            .stroke(glow.opacity(0.8), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(Double(i) * 180 - t * 14))
                            .shadow(color: glow, radius: 6)
                            .padding(s * 0.225)
                    }

                    // ⑨ 立体球核：偏心高光 + 边缘暗部 + 轮廓光 + 高光点
                    ZStack {
                        Circle()
                            .fill(RadialGradient(colors: [.white, glow, glow.opacity(0.55),
                                                          Color(red: 0.0, green: 0.18, blue: 0.38)],
                                                 center: UnitPoint(x: 0.36, y: 0.30),
                                                 startRadius: 2, endRadius: s * 0.24))
                        Circle()
                            .fill(RadialGradient(colors: [.clear, .black.opacity(0.38)],
                                                 center: UnitPoint(x: 0.42, y: 0.38),
                                                 startRadius: s * 0.10, endRadius: s * 0.21))
                        Circle().trim(from: 0.55, to: 0.92)
                            .stroke(.white.opacity(0.75), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                            .blur(radius: 0.6)
                        Circle().fill(.white.opacity(0.95))
                            .frame(width: s * 0.045, height: s * 0.045)
                            .blur(radius: 2)
                            .offset(x: -s * 0.075, y: -s * 0.085)
                        Circle().stroke(glow.opacity(0.65), lineWidth: 1)
                    }
                    .frame(width: s * 0.40, height: s * 0.40)
                    .scaleEffect(1 + (listening ? level * 0.30
                                      : (active ? CGFloat(breathe) * 0.055 : 0)))
                    .shadow(color: glow, radius: listening ? 42 : 26)
                    .shadow(color: .black.opacity(0.6), radius: 14, y: 8)

                    // ⑩ 核心下方微型数据字（装饰）
                    Text(thinking ? "CORE · THINKING" : (listening ? "CORE · LISTENING" : "CORE · ONLINE"))
                        .font(.system(size: 7, weight: .semibold, design: .monospaced))
                        .tracking(3)
                        .foregroundStyle(glow.opacity(0.55))
                        .offset(y: s * 0.335)
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
        .animation(.easeOut(duration: 0.12), value: level)
    }

    /// 一条倾斜轨道环：圆压成椭圆模拟透视，倾角随时间摆动，卫星点沿椭圆绕行。
    private func orbitalRing(s: CGFloat, t: Double, tilt: Double,
                             speed: Double, opacity: Double, dash: Bool) -> some View {
        let wobble = sin(t * 0.35 + tilt) * 9
        let a = t * speed
        let rx = s * 0.44, ry = s * 0.44 * 0.34
        return ZStack {
            Circle()
                .stroke(glow.opacity(opacity),
                        style: StrokeStyle(lineWidth: 1.1,
                                           dash: dash ? [5, 4] : []))
                .frame(width: rx * 2, height: ry * 2)
                .shadow(color: glow.opacity(0.6), radius: 4)
            // 卫星光点（前半圈亮、后半圈暗，造纵深）
            Circle().fill(.white)
                .frame(width: 4.5, height: 4.5)
                .shadow(color: glow, radius: 7)
                .opacity(sin(a) > 0 ? 1 : 0.35)
                .offset(x: CGFloat(cos(a)) * rx, y: CGFloat(sin(a)) * ry)
            Circle().fill(glow)
                .frame(width: 3, height: 3)
                .shadow(color: glow, radius: 5)
                .opacity(sin(a + .pi) > 0 ? 0.9 : 0.3)
                .offset(x: CGFloat(cos(a + .pi)) * rx, y: CGFloat(sin(a + .pi)) * ry)
        }
        .rotationEffect(.degrees(tilt + wobble))
    }
}

/// 深邃背景粒子：90 颗星尘缓慢上漂，大小/明暗不一，偶有十字微光。
/// 确定性伪随机（种子固定），不闪烁、不耗电刷屏，20fps 足够。
struct ParticleField: View {
    let cyan: Color
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0)) { ctx in
            Canvas { context, size in
                let t = ctx.date.timeIntervalSinceReferenceDate
                for i in 0..<90 {
                    // 固定种子哈希出位置/速度/大小
                    let h1 = fract(sin(Double(i) * 127.1) * 43758.5453)
                    let h2 = fract(sin(Double(i) * 311.7) * 12543.1234)
                    let h3 = fract(sin(Double(i) * 74.7) * 9876.5432)
                    let speed = 4 + h3 * 10                    // 每秒上漂像素
                    let x = h1 * size.width + sin(t * 0.25 + Double(i)) * 6
                    var y = (h2 * size.height - t * speed)
                        .truncatingRemainder(dividingBy: size.height)
                    if y < 0 { y += size.height }
                    let r = 0.6 + h3 * 1.7
                    let twinkle = 0.55 + 0.45 * sin(t * (0.8 + h2) + Double(i) * 1.7)
                    let alpha = (0.10 + h3 * 0.38) * twinkle
                    let rect = CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)
                    context.fill(Path(ellipseIn: rect),
                                 with: .color(cyan.opacity(alpha)))
                    if i % 17 == 0 {   // 偶有十字微光，装饰细节
                        var cross = Path()
                        cross.move(to: CGPoint(x: x - r * 4, y: y))
                        cross.addLine(to: CGPoint(x: x + r * 4, y: y))
                        cross.move(to: CGPoint(x: x, y: y - r * 4))
                        cross.addLine(to: CGPoint(x: x, y: y + r * 4))
                        context.stroke(cross, with: .color(cyan.opacity(alpha * 0.7)),
                                       lineWidth: 0.5)
                    }
                }
            }
        }
    }
    private func fract(_ v: Double) -> Double { v - floor(v) }
}

/// 四角取景框细线 + 角点，电影 HUD 的收边装饰。
struct CornerBrackets: View {
    let cyan: Color
    var body: some View {
        GeometryReader { geo in
            let inset: CGFloat = 12, len: CGFloat = 24
            let w = geo.size.width, h = geo.size.height
            Path { path in
                // 左上 / 右上 / 左下 / 右下
                path.move(to: CGPoint(x: inset, y: inset + len))
                path.addLine(to: CGPoint(x: inset, y: inset))
                path.addLine(to: CGPoint(x: inset + len, y: inset))
                path.move(to: CGPoint(x: w - inset - len, y: inset))
                path.addLine(to: CGPoint(x: w - inset, y: inset))
                path.addLine(to: CGPoint(x: w - inset, y: inset + len))
                path.move(to: CGPoint(x: inset, y: h - inset - len))
                path.addLine(to: CGPoint(x: inset, y: h - inset))
                path.addLine(to: CGPoint(x: inset + len, y: h - inset))
                path.move(to: CGPoint(x: w - inset - len, y: h - inset))
                path.addLine(to: CGPoint(x: w - inset, y: h - inset))
                path.addLine(to: CGPoint(x: w - inset, y: h - inset - len))
            }
            .stroke(cyan.opacity(0.38), lineWidth: 1)
        }
    }
}

/// 密钥存钥匙串，不落明文文件。保存/读取都按通道 account 对齐；
/// 保存先更新、没有再新增，并回读校验，失败不假装存好。
/// 空值不存、不删：输入框清空或切换通道的程序赋值都不能冲掉已有密钥。
enum KeychainStore {
    private static let service = "com.xiaoxie.jarvis"
    private static let defaultAccount = "modelKey"

    @discardableResult
    static func save(_ value: String, account: String = defaultAccount) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        let attrs: [String: Any] = [kSecValueData as String: Data(trimmed.utf8),
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            for (k, v) in attrs { add[k] = v }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        if status != errSecSuccess {
            // 更新/新增都失败时删掉重加一次（旧条目属性冲突等情况）
            SecItemDelete(query as CFDictionary)
            var add = query
            for (k, v) in attrs { add[k] = v }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        return status == errSecSuccess && load(account: account) == trimmed
    }

    static func load(account: String = defaultAccount) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
