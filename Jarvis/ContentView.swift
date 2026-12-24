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
    @State private var continuousActive = true   // 本次打开的连续听开关，说「退下」关
    @State private var modelKey = ""
    @State private var lastHandledText = ""
    @State private var lastHandledAt = Date.distantPast
    @State private var resumeWork: DispatchWorkItem?
    @Environment(\.scenePhase) private var scenePhase

    private let cyan = Color(red: 0.35, green: 0.85, blue: 1.0)
    private let deepBlue = Color(red: 0.02, green: 0.06, blue: 0.14)

    var body: some View {
        ZStack {
            LinearGradient(colors: [deepBlue, .black, Color(red: 0.0, green: 0.10, blue: 0.20)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            // 背景细网格光晕
            Circle().fill(cyan.opacity(0.10)).frame(width: 420, height: 420)
                .blur(radius: 90).offset(y: -180)

            VStack(spacing: 10) {
                header
                orbSection
                statusLine
                chatList
                if !priceKeyword.isEmpty { priceBar }
                quickChips
                inputBar
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            modelKey = KeychainStore.load(account: modelChannelId) ?? KeychainStore.load() ?? ""
            speaker.onFinish = { scheduleResume(delay: 0.5) }
            if !greeted {
                greeted = true
                let hello = JarvisBrain.greeting()
                lines.append(ChatLine(fromUser: false, text: hello))
                if voiceReply {
                    speaker.speak(hello)   // 说完自动继续听（连续对话）
                } else {
                    scheduleResume(delay: 0.8)
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // 从京东等软件切回来，连续对话自动接着听
            if phase == .active { scheduleResume(delay: 0.8) }
        }
        // 主动提醒（前台）：电量低、待办到点，播报一次不刷屏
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

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("J.A.R.V.I.S").font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundStyle(cyan).tracking(3)
                Text("贾维斯 · 智能管家").font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            Spacer()
            Button {
                voiceReply.toggle()
                if !voiceReply { speaker.stop() }
            } label: {
                Image(systemName: voiceReply ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .foregroundStyle(cyan)
                    .padding(9)
                    .background(Circle().stroke(cyan.opacity(0.5)))
            }
            Button { showSettings = true } label: {
                Image(systemName: "gearshape.fill").foregroundStyle(cyan)
                    .padding(9)
                    .background(Circle().stroke(cyan.opacity(0.5)))
            }
        }
        .padding(.top, 6)
    }

    private var orbSection: some View {
        Button {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            if speech.isListening {
                // 点圆环停下 = 暂停连续对话，再点恢复
                continuousActive = false
                resumeWork?.cancel()
                speech.toggle { _ in }
            } else {
                continuousActive = true
                speaker.stop()
                speech.toggle { text in handle(text) }
            }
        } label: {
            HoloOrb(listening: speech.isListening, speaking: speaker.isSpeaking,
                    level: CGFloat(speech.level), cyan: cyan)
                .frame(width: 210, height: 210)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(speech.isListening ? "正在听，点一下停" : "点圆环说话")
    }

    private var statusLine: some View {
        Text(speech.isListening
             ? (speech.transcript.isEmpty ? "正在聆听，先生…说「退下」我停" : speech.transcript)
             : (speaker.isSpeaking ? "贾维斯汇报中…"
                : (continuousMode && continuousActive ? "连续对话中，马上接着听…" : "点圆环说话，或在下面打字")))
            .font(.subheadline)
            .foregroundStyle(cyan.opacity(0.9))
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .frame(minHeight: 22)
            .animation(.easeInOut(duration: 0.25), value: speech.transcript)
    }

    private var chatList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(lines) { line in
                        HStack {
                            if line.fromUser { Spacer(minLength: 40) }
                            Text(line.text)
                                .font(.body)
                                .padding(.horizontal, 13).padding(.vertical, 9)
                                .foregroundStyle(.white)
                                .background(
                                    RoundedRectangle(cornerRadius: 16)
                                        .fill(line.fromUser ? cyan.opacity(0.28) : Color.white.opacity(0.07))
                                        .overlay(RoundedRectangle(cornerRadius: 16)
                                            .stroke(cyan.opacity(line.fromUser ? 0.55 : 0.22), lineWidth: 1))
                                )
                            if !line.fromUser { Spacer(minLength: 40) }
                        }
                        .id(line.id)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    if let err = speech.errorText {
                        Text(err).foregroundStyle(.orange).font(.footnote)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 300)
            .onChange(of: lines.count) { _, _ in
                if let last = lines.last {
                    withAnimation(.easeOut(duration: 0.3)) { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }

    /// 比价三家：选中高亮，点哪家开哪家，关键词记住可改
    private var priceBar: some View {
        VStack(spacing: 8) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(cyan)
                TextField("比价关键词", text: $priceKeyword)
                    .foregroundStyle(.white)
                    .submitLabel(.search)
                if !priceKeyword.isEmpty {
                    Button { priceKeyword = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.5))
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.06))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(cyan.opacity(0.3))))
            HStack(spacing: 10) {
                ForEach(PriceSites.allCases, id: \.self) { site in
                    Button {
                        withAnimation(.spring(duration: 0.3)) { selectedSite = site }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        site.openSearch(priceKeyword.isEmpty ? "耳机" : priceKeyword)
                    } label: {
                        Label(site.rawValue, systemImage: site.icon)
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .foregroundStyle(selectedSite == site ? .black : cyan)
                            .background(RoundedRectangle(cornerRadius: 13)
                                .fill(selectedSite == site ? cyan : cyan.opacity(0.12))
                                .overlay(RoundedRectangle(cornerRadius: 13).stroke(cyan.opacity(0.6))))
                    }
                }
            }
        }
    }

    private var quickChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(["打开微信", "帮我比价耳机", "今天天气怎么样", "状态汇报", "提醒我买牛奶", "打开抖音"], id: \.self) { chip in
                    Button(chip) { handle(chip) }
                        .font(.footnote)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .foregroundStyle(cyan)
                        .background(Capsule().stroke(cyan.opacity(0.45)))
                }
            }
        }
    }

    private var inputBar: some View {
        HStack(spacing: 10) {
            TextField("跟贾维斯说…", text: $draft)
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 11)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.07))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(cyan.opacity(0.3))))
                .submitLabel(.send)
                .onSubmit { sendDraft() }
            Button { sendDraft() } label: {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 34)).foregroundStyle(cyan)
            }
            .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section("语音回复") {
                    Toggle("管家朗读回复", isOn: $voiceReply)
                    Toggle("连续对话（答完自动接着听，说「退下」停）", isOn: $continuousMode)
                        .onChange(of: continuousMode) { _, on in
                            continuousActive = on
                            if on { scheduleResume(delay: 0.5) } else { resumeWork?.cancel() }
                        }
                }
                Section("大模型通道（一键选，只填一次密钥）") {
                    Picker("通道", selection: $modelChannelId) {
                        ForEach(ModelChannel.presets) { ch in
                            Text(ch.name).tag(ch.id)
                        }
                    }
                    .onChange(of: modelChannelId) { _, id in
                        if let ch = ModelChannel.presets.first(where: { $0.id == id }), id != "custom" {
                            modelBaseURL = ch.baseURL
                            modelName = ch.model
                        }
                        modelKey = KeychainStore.load(account: id) ?? ""
                    }
                    if let ch = ModelChannel.presets.first(where: { $0.id == modelChannelId }) {
                        Text(ch.note).font(.footnote).foregroundStyle(.secondary)
                    }
                    SecureField("密钥（只填这一次，存本机，不发聊天）", text: $modelKey)
                        .onChange(of: modelKey) { _, v in KeychainStore.save(v, account: modelChannelId) }
                    TextField("接口地址", text: $modelBaseURL).autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("模型名", text: $modelName).autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Text(modelKey.isEmpty
                         ? "还没填密钥：填上火山方舟的密钥，闲聊问答就全走 DeepSeek V3 免费额度。"
                         : "已填密钥：闲聊、问答、听不懂的指令全走大模型。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    Text("付款、Face ID、验证码永远由您本人确认，贾维斯不自动付。发送短信、打电话也会先请您确认。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
            .toolbar { Button("完成") { showSettings = false } }
        }
        .preferredColorScheme(.dark)
    }

    private func sendDraft() {
        let text = draft
        draft = ""
        handle(text)
    }


    /// 回复去重：和上一条贾维斯回复一模一样就不刷屏、不重复播报。
    private func reply(_ text: String, speakText: String? = nil) {
        if let last = lines.last, !last.fromUser, last.text == text {
            scheduleResume(delay: 0.5)
            return
        }
        withAnimation { lines.append(ChatLine(fromUser: false, text: text)) }
        if voiceReply {
            speaker.speak(speakText ?? text)   // 说完由 onFinish 自动接着听
        } else {
            scheduleResume(delay: 0.5)
        }
    }

    /// 连续对话：答完自动继续听下一句。前台才行，后台偷听唤醒苹果不允许。
    private func scheduleResume(delay: TimeInterval) {
        resumeWork?.cancel()
        guard continuousMode, continuousActive else { return }
        let work = DispatchWorkItem {
            guard continuousMode, continuousActive, pending == nil,
                  !speech.isListening, !speaker.isSpeaking, scenePhase == .active else { return }
            speech.toggle { text in handle(text) }
        }
        resumeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func isStopCommand(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: CharacterSet(charactersIn: "，。,.！! 　"))
        return ["退下", "休息", "休息吧", "你休息", "你退下", "停下", "不用听了", "闭嘴", "没事了", "好了退下"]
            .contains(t) || t.hasPrefix("退下") || t.hasSuffix("退下")
    }

    private func handle(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { scheduleResume(delay: 0.4); return }
        // 指令去重：同一句短时间内重复送达（识别/连点）只办一次
        if text == lastHandledText, Date().timeIntervalSince(lastHandledAt) < 10 {
            scheduleResume(delay: 0.5)
            return
        }
        lastHandledText = text
        lastHandledAt = Date()
        withAnimation { lines.append(ChatLine(fromUser: true, text: text)) }

        if isStopCommand(text) {
            continuousActive = false
            resumeWork?.cancel()
            awaitingProduct = false
            reply("好的，先生，我退下了。点圆环随时叫我。")
            return
        }

        let action = JarvisBrain.parse(text, lastKeyword: lastPriceKeyword, awaitingProduct: awaitingProduct)
        awaitingProduct = false

        switch action {
        case .replyOnly(let t) where t == "__UNKNOWN__":
            askModel(text)
        case .priceAsk:
            awaitingProduct = true
            reply(action.confirmText)
        case .priceFollowUp:
            reply(action.confirmText)
        case .priceCompare(let kw):
            lastPriceKeyword = kw
            withAnimation(.spring(duration: 0.35)) { priceKeyword = kw; selectedSite = .jd }
            reply("好的，先生。正在查「\(kw)」的价格…", speakText: "好的，先生，正在查\(kw)的价格。")
            Task {
                let (brief, _) = await SearchService.priceBriefing(keyword: kw)
                reply(brief)
                // 播报完再自动打开京东（按播报长度等），三家按钮保留切换
                let wait = voiceReply ? min(max(Double(brief.count) / 4.5, 2.0), 12.0) : 0.6
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                    action.perform { fail in reply(fail) }
                }
            }
        case .weather(let city):
            reply(action.confirmText, speakText: "好的，先生，正在查天气。")
            Task {
                do { reply(try await WeatherService.report(city: city)) }
                catch { reply(error.localizedDescription) }
            }
        case .news(let topic):
            lastTopic = topic
            reply(action.confirmText, speakText: "好的，先生，正在查。")
            Task { await searchAndBrief(query: "\(topic) 新闻", topic: topic, fallback: nil) }
        case .webSearch(let kw):
            lastTopic = kw
            reply(action.confirmText, speakText: "好的，先生，正在查。")
            Task { await searchAndBrief(query: kw, topic: kw, fallback: action) }
        case .statusReport:
            Task { await fullStatusReport() }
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
                pending = action
            } else {
                action.perform { fail in reply(fail) }
            }
        }
    }

    /// 搜索/新闻：自己查、自己总结播报；查不到如实说，搜索类兜底打开网页。
    private func searchAndBrief(query: String, topic: String, fallback: JarvisAction?) async {
        let hits = await SearchService.search(query)
        guard !hits.isEmpty else {
            if let fallback {
                reply("先生，「\(topic)」我没查到可靠结果，打开网页您看看。")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    fallback.perform { fail in reply(fail) }
                }
            } else {
                reply("先生，\(topic)我没查到，不敢瞎报。稍后再试试。")
            }
            return
        }
        // 接了大模型就让它总结，没接就本地拼标题摘要，都不编造
        let client = ModelClient(baseURL: modelBaseURL, apiKey: modelKey, model: modelName)
        if client.isConfigured {
            let material = hits.prefix(5).map { "标题：\($0.title)\n摘要：\($0.snippet)" }.joined(separator: "\n---\n")
            let prompt = "根据下面查到的公开结果，用管家口吻简短总结「\(topic)」给先生听，不超过150字，只用材料里的事实，不编造：\n\(material)"
            if let summary = try? await client.ask(prompt) {
                reply(summary)
                return
            }
        }
        reply(SearchService.briefing(topic: topic, hits: hits))
    }

    /// 状态监测汇报：时间、电量、天气、待办，一次说清。
    private func fullStatusReport() async {
        var s = JarvisBrain.statusReport()
        if let weather = try? await WeatherService.report(city: "") {
            s += weather.replacingOccurrences(of: "先生，", with: "")
        }
        let todos = await ReminderMaker.upcoming()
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
        reply(s)
    }

    /// 主动提醒：电量低、待办到点（前台播报，各提醒一次）。
    private func proactiveCheck() {
        guard scenePhase == .active, !speech.isListening else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        let level = UIDevice.current.batteryLevel
        if level >= 0, level <= 0.2, !batteryWarned {
            batteryWarned = true
            reply("先生，电量只剩\(Int(level * 100))%了，建议插上充电，免得我中途下线。")
            return
        }
        if level > 0.3 { batteryWarned = false }
        Task {
            let todos = await ReminderMaker.upcoming()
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

    /// 闲聊/问答/听不懂：全走大模型（默认火山方舟 DeepSeek V3 免费额度），带上下文。
    private func askModel(_ text: String) {
        let client = ModelClient(baseURL: modelBaseURL, apiKey: modelKey, model: modelName)
        guard client.isConfigured else {
            reply("先生，这句要大模型来答。去右上角设置，通道已选好火山方舟 DeepSeek V3，只填一次密钥就行，填完所有问答都走它。")
            return
        }
        let history = lines.dropLast().suffix(6).map { ($0.fromUser, $0.text) }
        Task {
            do { reply(try await client.ask(text, history: Array(history), memory: jarvisMemory)) }
            catch { reply(error.localizedDescription) }
        }
    }

}

/// 蓝光全息圆环：多层旋转刻度环 + 呼吸光晕，听话时随音量涨缩，汇报时脉动。
struct HoloOrb: View {
    let listening: Bool
    let speaking: Bool
    let level: CGFloat
    let cyan: Color
    @State private var spin = false
    @State private var breathe = false

    var body: some View {
        ZStack {
            Circle().fill(cyan.opacity(listening ? 0.22 : 0.12))
                .blur(radius: 34)
                .scaleEffect(breathe ? 1.08 : 0.94)
            // 外刻度环
            Circle().stroke(cyan.opacity(0.35), style: StrokeStyle(lineWidth: 2, dash: [3, 9]))
                .rotationEffect(.degrees(spin ? 360 : 0))
            // 中环弧段
            ForEach(0..<3, id: \.self) { i in
                Circle().trim(from: 0, to: 0.22)
                    .stroke(cyan, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(Double(i) * 120 + (spin ? -360 : 0)))
                    .shadow(color: cyan, radius: 7)
                    .padding(16)
            }
            // 内环
            Circle().stroke(cyan.opacity(0.75), lineWidth: 1.5).padding(38)
                .shadow(color: cyan.opacity(0.8), radius: 6)
            Circle().stroke(cyan.opacity(0.3), style: StrokeStyle(lineWidth: 8, dash: [14, 7]))
                .padding(50)
                .rotationEffect(.degrees(spin ? 360 : 0))
            // 核心
            Circle()
                .fill(RadialGradient(colors: [.white, cyan, cyan.opacity(0.15)],
                                     center: .center, startRadius: 2, endRadius: 52))
                .frame(width: 86, height: 86)
                .scaleEffect(1 + (listening ? level * 0.35 : (speaking && breathe ? 0.07 : 0)))
                .shadow(color: cyan, radius: listening ? 30 : 18)
            Image(systemName: listening ? "waveform" : "mic.fill")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(Color(red: 0.0, green: 0.15, blue: 0.25))
        }
        .animation(.easeOut(duration: 0.12), value: level)
        .onAppear {
            withAnimation(.linear(duration: 26).repeatForever(autoreverses: false)) { spin = true }
            withAnimation(.easeInOut(duration: 2.4).repeatForever(autoreverses: true)) { breathe = true }
        }
    }
}

/// 密钥存钥匙串，不落明文文件
enum KeychainStore {
    private static let service = "com.xiaoxie.jarvis"
    private static let defaultAccount = "modelKey"

    static func save(_ value: String, account: String = defaultAccount) {
        let data = Data(value.utf8)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
        if value.isEmpty { return }
        var add = query
        add[kSecValueData as String] = data
        SecItemAdd(add as CFDictionary, nil)
    }

    static func load(account: String = defaultAccount) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
