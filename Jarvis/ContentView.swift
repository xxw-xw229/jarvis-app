import SwiftUI
import UIKit
import Security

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
    @AppStorage("modelBaseURL") private var modelBaseURL = ""
    @AppStorage("modelName") private var modelName = ""
    @AppStorage("voiceReply") private var voiceReply = true
    @State private var modelKey = ""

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
            modelKey = KeychainStore.load() ?? ""
            if !greeted {
                greeted = true
                let hello = JarvisBrain.greeting()
                lines.append(ChatLine(fromUser: false, text: hello))
                if voiceReply { speaker.speak(hello) }
            }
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
            speaker.stop()
            speech.toggle { text in handle(text) }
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
             ? (speech.transcript.isEmpty ? "正在聆听，先生…" : speech.transcript)
             : (speaker.isSpeaking ? "贾维斯汇报中…" : "点圆环说话，或在下面打字"))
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
                }
                Section("模型通道（可选，不填也能用本地指令）") {
                    TextField("接口地址", text: $modelBaseURL).autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("模型名", text: $modelName).autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField("密钥（只填在这里，不发聊天）", text: $modelKey)
                        .onChange(of: modelKey) { _, v in KeychainStore.save(v) }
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

    private func reply(_ text: String) {
        withAnimation { lines.append(ChatLine(fromUser: false, text: text)) }
        if voiceReply { speaker.speak(text) }
    }

    private func handle(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        withAnimation { lines.append(ChatLine(fromUser: true, text: text)) }
        let action = JarvisBrain.parse(text)

        if case .replyOnly(let t) = action, t == "__UNKNOWN__" {
            let client = ModelClient(baseURL: modelBaseURL, apiKey: modelKey, model: modelName)
            if client.isConfigured {
                reply("先生，稍等，我想一下。")
                Task {
                    do { reply(try await client.ask(text)) }
                    catch { reply("先生，模型通道没通：\(error.localizedDescription)") }
                }
            } else {
                reply(JarvisBrain.unknownReply)
            }
            return
        }

        if case .priceCompare(let kw) = action {
            withAnimation(.spring(duration: 0.35)) { priceKeyword = kw }
        }
        reply(action.confirmText)
        if action.needsConfirm {
            pending = action
        } else {
            action.perform { fail in reply(fail) }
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
    private static let account = "modelKey"

    static func save(_ value: String) {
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

    static func load() -> String? {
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
