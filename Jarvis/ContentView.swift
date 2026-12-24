import SwiftUI
import UIKit
import Security
import Combine

struct ChatLine: Identifiable {
    let id = UUID()
    let fromUser: Bool
    let text: String
}

/// 钢铁侠式界面：深空底、蓝光全息圆环、管家播报。表面简单，点圆环说话。
///
/// 状态机规矩（防抢听/防卡死）：
/// - thinking 期间（查天气/比价/新闻/搜索/大模型/状态汇报）绝不恢复聆听，
///   中间句「正在查」用 keepThinking 播报，说完也不听；
/// - 设置页打开、确认弹窗出现、打字聚焦时暂停连续听，关掉/失焦后恢复；
/// - 连续空识别 3 次或识别报错就停连续听并提示，点圆环继续，不无限重启；
/// - workToken 代次号：新指令/点圆环打断/说退下都会让旧异步任务作废，
///   旧结果不播报、不跳转；查价方式开关：内部自己查（默认）查完播报不跳外部，
///   打开手机软件查才跳京东（淘宝/拼多多按钮切换）；搜索/新闻始终内部查完播报。
struct ContentView: View {
    @StateObject private var speech = SpeechRecognizer()
    @StateObject private var speaker = Speaker()
    @State private var lines: [ChatLine] = []
    @State private var draft = ""
    @State private var pending: JarvisAction?
    @State private var showSettings = false
    @State private var priceKeyword = ""
    @State private var selectedSite: PriceSites = .jd
    @State private var greeted = false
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
    /// external=打开手机软件查（跳京东搜索，淘宝/拼多多按钮切换）
    @AppStorage("priceCheckMode") private var priceCheckMode = "internal"
    @State private var continuousActive = true   // 本次打开的连续听开关，说「退下」关
    @State private var modelKey = ""
    @State private var lastHandledText = ""
    @State private var lastHandledAt = Date.distantPast
    @State private var resumeWork: DispatchWorkItem?
    @State private var deferredWork: DispatchWorkItem?   // 语音关时的延迟跳转/回调，可取消
    @State private var speechDone: (() -> Void)?         // 当前播报说完要做的事（比价跳转等）
    @State private var thinking = false                  // 异步查询中，期间不听
    @State private var thinkingText = ""                 // 思考中文案，状态药丸下显示
    @State private var notice: String?                   // 暂停提示（没听清/识别出错）
    @State private var emptyCount = 0                    // 连续空识别次数
    @State private var workToken = 0                     // 任务代次号，旧任务结果作废
    @FocusState private var focus: Field?
    @Environment(\.scenePhase) private var scenePhase

    private enum Field: Hashable { case draft, price }

    private let cyan = Color(red: 0.35, green: 0.85, blue: 1.0)
    private let deepBlue = Color(red: 0.02, green: 0.06, blue: 0.14)

    var body: some View {
        ZStack {
            background
            VStack(spacing: 8) {
                header
                orbSection
                StatusPill(label: stateLabel, color: stateColor, pulsing: statePulsing)
                if focus == nil { statusDetail }
                chatList
                if !priceKeyword.isEmpty { priceBar }
                if focus == nil { quickChips }
                inputBar
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 8)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            normalizeModelConfig()
            if !greeted {
                greeted = true
                reply(JarvisBrain.greeting())   // 说完自动继续听（连续对话）
            }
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
        // 打字聚焦暂停听，失焦恢复
        .onChange(of: focus) { _, field in
            if field != nil { pauseListening() } else { scheduleResume(delay: 0.5) }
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
            LinearGradient(colors: [deepBlue, .black, Color(red: 0.0, green: 0.10, blue: 0.20)],
                           startPoint: .top, endPoint: .bottom)
            // 圆环背后的光晕
            Circle().fill(cyan.opacity(0.10)).frame(width: 420, height: 420)
                .blur(radius: 90).offset(y: -170)
            // HUD 四角标
            HudCorners(color: cyan.opacity(0.30))
        }
        .ignoresSafeArea()
    }

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 1) {
                Text("J.A.R.V.I.S").font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundStyle(cyan).tracking(4)
                Text("贾维斯 · 智能管家").font(.caption2).foregroundStyle(.white.opacity(0.45)).tracking(2)
            }
            Spacer()
            headerButton(voiceReply ? "speaker.wave.2.fill" : "speaker.slash.fill") {
                voiceReply.toggle()
            }
            headerButton("gearshape") { showSettings = true }
        }
        .padding(.top, 4)
    }

    private func headerButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(cyan)
                .frame(width: 36, height: 36)
                .background(Circle().stroke(cyan.opacity(0.45), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private var orbSection: some View {
        Button { orbTapped() } label: {
            HoloOrb(listening: speech.isListening, speaking: speaker.isSpeaking, thinking: thinking,
                    level: CGFloat(speech.level), cyan: cyan)
                .frame(width: focus == nil ? 196 : 88, height: focus == nil ? 196 : 88)
        }
        .buttonStyle(.plain)
        .animation(.easeInOut(duration: 0.3), value: focus)
        .accessibilityLabel(speech.isListening ? "正在听，点一下暂停" : "点圆环说话")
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

    // 状态药丸：聆听/思考中/汇报中/已暂停/待命，一眼看清，不同亮度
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
            return speech.transcript.isEmpty ? "先生，请说…说「退下」我停" : speech.transcript
        case .thinking:
            return thinkingText.isEmpty ? "正在想…" : thinkingText
        case .speaking:
            return "点圆环可打断"
        case .paused:
            return notice ?? "点圆环继续"
        case .standby:
            return continuousMode && continuousActive ? "连续对话中，马上接着听…" : "点圆环说话，或在下面打字"
        }
    }

    private var statusDetail: some View {
        Text(stateDetail)
            .font(.footnote)
            .foregroundStyle(jarvisState == .listening ? cyan.opacity(0.9) : .white.opacity(0.6))
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .frame(minHeight: 18)
            .animation(.easeInOut(duration: 0.25), value: stateDetail)
    }

    /// 对话区极简细线风：角色小字 + 正文 + 发丝分隔线，不堆大气泡。
    private var chatList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lines) { line in
                        HStack(alignment: .top, spacing: 8) {
                            Text(line.fromUser ? "您" : "J")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(line.fromUser ? .white.opacity(0.45) : cyan)
                                .frame(width: 16, alignment: .leading)
                                .padding(.top, 2)
                            Text(line.text)
                                .font(.subheadline)
                                .foregroundStyle(line.fromUser ? .white.opacity(0.72) : .white.opacity(0.95))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 6)
                        .overlay(alignment: .bottom) {
                            Rectangle().fill(cyan.opacity(line.fromUser ? 0.05 : 0.12)).frame(height: 0.5)
                        }
                        .id(line.id)
                    }
                }
            }
            .frame(minHeight: 40, maxHeight: .infinity)
            .layoutPriority(1)
            .onChange(of: lines.count) { _, _ in
                if let last = lines.last {
                    withAnimation(.easeOut(duration: 0.3)) { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }

    /// 比价三家单行紧凑：关键词可改，点哪家开哪家，选中高亮。
    private var priceBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.caption).foregroundStyle(cyan.opacity(0.8))
            TextField("比价关键词", text: $priceKeyword)
                .font(.subheadline)
                .foregroundStyle(.white)
                .focused($focus, equals: .price)
                .submitLabel(.search)
                .onSubmit { submitPrice() }
            if !priceKeyword.isEmpty {
                Button { focus = nil; priceKeyword = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption).foregroundStyle(.white.opacity(0.4))
                }
                .buttonStyle(.plain)
            }
            ForEach(PriceSites.allCases, id: \.self) { site in
                Button {
                    // 手动选家优先：取消自动跳转和正在念的简报
                    workToken += 1
                    thinking = false
                    cancelDeferred()
                    speechDone = nil
                    speaker.stop()
                    withAnimation(.spring(duration: 0.3)) { selectedSite = site }
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    focus = nil
                    site.openSearch(priceKeyword.isEmpty ? "耳机" : priceKeyword)
                } label: {
                    Text(site.rawValue)
                        .font(.caption.weight(selectedSite == site ? .bold : .regular))
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .foregroundStyle(selectedSite == site ? .black : cyan)
                        .background(Capsule()
                            .fill(selectedSite == site ? cyan : cyan.opacity(0.10))
                            .overlay(Capsule().stroke(cyan.opacity(0.5), lineWidth: 1)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(cyan.opacity(0.28), lineWidth: 1)))
    }

    private func submitPrice() {
        let kw = priceKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return }
        handle("帮我比价\(kw)")
    }

    private var quickChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(["打开微信", "帮我比价耳机", "今天天气怎么样", "状态汇报", "提醒我买牛奶", "打开抖音"], id: \.self) { chip in
                    Button(chip) { handle(chip) }
                        .font(.caption)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .foregroundStyle(cyan.opacity(0.9))
                        .background(Capsule().stroke(cyan.opacity(0.35), lineWidth: 1))
                }
            }
        }
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            TextField("跟贾维斯说…", text: $draft)
                .font(.subheadline)
                .foregroundStyle(.white)
                .focused($focus, equals: .draft)
                .submitLabel(.send)
                .onSubmit { sendDraft() }
            Button { sendDraft() } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(draft.trimmingCharacters(in: .whitespaces).isEmpty ? cyan.opacity(0.3) : cyan)
            }
            .buttonStyle(.plain)
            .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(cyan.opacity(0.28), lineWidth: 1)))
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
                    Picker("查价方式", selection: $priceCheckMode) {
                        Text("内部自己查").tag("internal")
                        Text("打开手机软件查").tag("external")
                    }
                    .pickerStyle(.segmented)
                    Text(priceCheckMode == "external"
                         ? "说「帮我比价耳机」，我直接打开京东搜索耳机；回贾维斯点淘宝、拼多多按钮切换看。只打开看价，下单付款您本人确认。"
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
                            KeychainStore.save(v.trimmingCharacters(in: .whitespacesAndNewlines),
                                               account: modelChannelId)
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
                    Text("付款、Face ID、验证码永远由您本人确认，贾维斯不自动付。发送短信、打电话也会先请您确认。")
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

    // MARK: - 聆听调度

    /// 暂停连续听：停聆听 + 取消待恢复。设置/弹窗/打字/切后台都走这里。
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
        focus = nil   // 点圆环说话先收键盘
        notice = nil
        speech.start { text in handleRecognized(text) }
    }

    /// 连续对话：答完自动继续听下一句。思考/播报/弹窗/设置/打字/后台时绝不听，
    /// 到点再验一遍守卫。前台才行，后台偷听唤醒苹果不允许。
    private func scheduleResume(delay: TimeInterval) {
        resumeWork?.cancel()
        guard continuousMode, continuousActive else { return }
        let work = DispatchWorkItem {
            guard continuousMode, continuousActive, !thinking, pending == nil,
                  !showSettings, focus == nil,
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

    private func sendDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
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
                reply("好的，先生。查价方式已切到打开手机软件查：以后比价我直接打开京东搜索，淘宝、拼多多按钮切换。设置里也能改回来。")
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
            withAnimation(.spring(duration: 0.35)) { priceKeyword = kw; selectedSite = .jd }
            if priceCheckMode == "external" {
                // 打开手机软件查：一句话说完播报就跳京东搜索，不用先生再点；
                // 回贾维斯后淘宝/拼多多按钮一键切换。播报真结束才跳，新指令可取消
                reply("好的，先生。按您选的打开软件查，正在打开京东搜索「\(kw)」；看完回贾维斯，点淘宝、拼多多按钮切换。只看价，下单付款您本人确认。",
                      speakText: "好的，先生，正在打开京东搜索\(kw)。",
                      onDone: {
                          guard token == workToken else { return }
                          PriceSites.jd.openSearch(kw)
                      })
            } else {
                // 内部自己查（默认）：内部查完直接播报结论，绝不跳京东等外部软件，
                // 一句话自主完成，不用来回切；明确说「打开京东」或亲手点按钮才打开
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

    /// 主动提醒忙碌守卫：只挡思考/播报/弹窗/设置/打字。
    /// 空闲聆听不挡——reply 播报前会先停聆听，说完自动接着听，提醒照常报。
    private var busyForProactive: Bool {
        thinking || speaker.isSpeaking || pending != nil || showSettings
            || focus != nil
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
        let history = lines.dropLast().suffix(6).map { ($0.fromUser, $0.text) }
        thinking = true
        thinkingText = "正在想…"
        reply("稍等，先生，我想想。", keepThinking: true)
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

/// 状态药丸：圆点 + 状态字，忙时呼吸闪烁。
private struct StatusPill: View {
    let label: String
    let color: Color
    let pulsing: Bool
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(color).frame(width: 7, height: 7)
                .opacity(pulsing ? (pulse ? 1.0 : 0.35) : 0.9)
                .shadow(color: color, radius: pulsing ? 6 : 2)
            Text(label)
                .font(.subheadline.weight(.semibold))
                .tracking(3)
                .foregroundStyle(color)
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .background(Capsule().fill(color.opacity(0.13))
            .overlay(Capsule().stroke(color.opacity(0.55), lineWidth: 1)))
        .animation(.easeInOut(duration: 0.3), value: label)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true }
        }
    }
}

/// HUD 四角标：屏幕四角的 L 形细线。
private struct HudCorners: View {
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let inset: CGFloat = 12, len: CGFloat = 22
            Path { p in
                p.move(to: CGPoint(x: inset, y: inset + len))
                p.addLine(to: CGPoint(x: inset, y: inset))
                p.addLine(to: CGPoint(x: inset + len, y: inset))
                p.move(to: CGPoint(x: w - inset - len, y: inset))
                p.addLine(to: CGPoint(x: w - inset, y: inset))
                p.addLine(to: CGPoint(x: w - inset, y: inset + len))
                p.move(to: CGPoint(x: inset, y: h - inset - len))
                p.addLine(to: CGPoint(x: inset, y: h - inset))
                p.addLine(to: CGPoint(x: inset + len, y: h - inset))
                p.move(to: CGPoint(x: w - inset - len, y: h - inset))
                p.addLine(to: CGPoint(x: w - inset, y: h - inset))
                p.addLine(to: CGPoint(x: w - inset, y: h - inset - len))
            }
            .stroke(color, lineWidth: 1.5)
        }
        .allowsHitTesting(false)
    }
}

/// 蓝光全息圆环：刻度环 + 旋转弧段 + 呼吸光晕，听话时随音量涨缩，
/// 思考时更亮、汇报时脉动。尺寸自适应，打字时缩小也不变形。
struct HoloOrb: View {
    let listening: Bool
    let speaking: Bool
    let thinking: Bool
    let level: CGFloat
    let cyan: Color
    @State private var spin = false
    @State private var breathe = false

    private var glow: Color {
        thinking ? Color(red: 0.65, green: 0.95, blue: 1.0) : cyan
    }

    var body: some View {
        GeometryReader { geo in
            let s = min(geo.size.width, geo.size.height)
            ZStack {
                Circle().fill(glow.opacity(listening || thinking ? 0.22 : 0.12))
                    .blur(radius: s * 0.17)
                    .scaleEffect(breathe ? 1.08 : 0.94)
                // 外刻度环
                ForEach(0..<48, id: \.self) { i in
                    Rectangle()
                        .fill(glow.opacity(i % 4 == 0 ? 0.75 : 0.32))
                        .frame(width: 1.5, height: i % 4 == 0 ? s * 0.04 : s * 0.022)
                        .offset(y: -(s / 2 - s * 0.025))
                        .rotationEffect(.degrees(Double(i) * 7.5))
                }
                // 中环弧段
                ForEach(0..<3, id: \.self) { i in
                    Circle().trim(from: 0, to: 0.22)
                        .stroke(glow, style: StrokeStyle(lineWidth: max(s * 0.026, 2), lineCap: .round))
                        .rotationEffect(.degrees(Double(i) * 120 + (spin ? -360 : 0)))
                        .shadow(color: glow, radius: 7)
                        .padding(s * 0.085)
                }
                // 内环
                Circle().stroke(glow.opacity(0.75), lineWidth: 1.5).padding(s * 0.20)
                    .shadow(color: glow.opacity(0.8), radius: 6)
                Circle().stroke(glow.opacity(0.3),
                                style: StrokeStyle(lineWidth: max(s * 0.04, 3), dash: [14, 7]))
                    .padding(s * 0.26)
                    .rotationEffect(.degrees(spin ? 360 : 0))
                // 核心
                Circle()
                    .fill(RadialGradient(colors: [.white, glow, glow.opacity(0.15)],
                                         center: .center, startRadius: 2, endRadius: s * 0.27))
                    .frame(width: s * 0.44, height: s * 0.44)
                    .scaleEffect(1 + (listening ? level * 0.35 : ((speaking || thinking) && breathe ? 0.07 : 0)))
                    .shadow(color: glow, radius: listening ? 30 : 18)
                Image(systemName: listening ? "waveform"
                      : thinking ? "ellipsis"
                      : speaking ? "speaker.wave.2.fill" : "mic.fill")
                    .font(.system(size: s * 0.13, weight: .semibold))
                    .foregroundStyle(Color(red: 0.0, green: 0.15, blue: 0.25))
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .animation(.easeOut(duration: 0.12), value: level)
        .onAppear {
            withAnimation(.linear(duration: 26).repeatForever(autoreverses: false)) { spin = true }
            withAnimation(.easeInOut(duration: 2.4).repeatForever(autoreverses: true)) { breathe = true }
        }
    }
}

/// 密钥存钥匙串，不落明文文件。保存/读取都按通道 account 对齐；
/// 保存先更新、没有再新增，并回读校验，失败不假装存好。
enum KeychainStore {
    private static let service = "com.xiaoxie.jarvis"
    private static let defaultAccount = "modelKey"

    @discardableResult
    static func save(_ value: String, account: String = defaultAccount) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        if trimmed.isEmpty {
            SecItemDelete(query as CFDictionary)
            return true
        }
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
