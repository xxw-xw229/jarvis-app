import SwiftUI

struct ChatLine: Identifiable {
    let id = UUID()
    let fromUser: Bool
    let text: String
}

struct ContentView: View {
    @StateObject private var speech = SpeechRecognizer()
    @State private var lines: [ChatLine] = [
        ChatLine(fromUser: false, text: "我是贾维斯。按住下面按钮说话，或者打字。试试：打开微信、帮我比价耳机。")
    ]
    @State private var draft = ""
    @State private var pending: JarvisAction?
    @State private var showSettings = false
    @AppStorage("modelBaseURL") private var modelBaseURL = ""
    @AppStorage("modelName") private var modelName = ""
    @State private var modelKey = ""   // 只存内存这一版；正式版进钥匙串

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(lines) { line in
                            HStack {
                                if line.fromUser { Spacer() }
                                Text(line.text)
                                    .padding(10)
                                    .background(line.fromUser ? Color.blue.opacity(0.85) : Color.gray.opacity(0.18))
                                    .foregroundStyle(line.fromUser ? .white : .primary)
                                    .clipShape(RoundedRectangle(cornerRadius: 14))
                                if !line.fromUser { Spacer() }
                            }
                        }
                        if speech.isListening {
                            Text(speech.transcript.isEmpty ? "正在听…" : speech.transcript)
                                .foregroundStyle(.secondary)
                        }
                        if let err = speech.errorText {
                            Text(err).foregroundStyle(.red).font(.footnote)
                        }
                    }
                    .padding()
                }

                // 比价三家并排
                HStack {
                    ForEach(PriceSites.allCases, id: \.self) { site in
                        Button(site.rawValue) {
                            let kw = draft.isEmpty ? "耳机" : draft
                            if let url = site.searchURL(kw) { UIApplication.shared.open(url) }
                        }
                        .buttonStyle(.bordered)
                    }
                }

                HStack {
                    TextField("打字也行", text: $draft)
                        .textFieldStyle(.roundedBorder)
                    Button("发送") { handle(draft); draft = "" }
                        .disabled(draft.isEmpty)
                }
                .padding(.horizontal)

                Button {
                    speech.toggle { text in handle(text) }
                } label: {
                    Label(speech.isListening ? "停" : "说话", systemImage: speech.isListening ? "stop.circle.fill" : "mic.circle.fill")
                        .font(.title2)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
            .navigationTitle("贾维斯")
            .toolbar {
                Button("设置") { showSettings = true }
            }
            .sheet(isPresented: $showSettings) {
                Form {
                    Section("模型通道（可选，不填也能用本地指令）") {
                        TextField("接口地址", text: $modelBaseURL)
                            .autocorrectionDisabled()
                        TextField("模型名", text: $modelName)
                            .autocorrectionDisabled()
                        SecureField("密钥（只填在这里，不发聊天）", text: $modelKey)
                    }
                    Section {
                        Text("付款、Face ID、验证码永远你本人确认，贾维斯不自动付。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .confirmationDialog("确认一下", isPresented: Binding(
                get: { pending != nil },
                set: { if !$0 { pending = nil } }
            ), titleVisibility: .visible) {
                Button("好，就这样") {
                    pending?.perform()
                    pending = nil
                }
                Button("算了", role: .cancel) { pending = nil }
            } message: {
                Text(pending?.confirmText ?? "")
            }
        }
    }

    private func handle(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        lines.append(ChatLine(fromUser: true, text: text))
        let action = JarvisBrain.parse(text)
        lines.append(ChatLine(fromUser: false, text: action.confirmText))
        if action.needsConfirm {
            pending = action
        } else {
            action.perform()
        }
    }
}
