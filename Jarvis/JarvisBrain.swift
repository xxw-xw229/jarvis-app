import Foundation

/// 大脑：本地规则先听懂常用指令（离线、免费、快）；听不懂再送模型通道。
/// 管家式回复，称呼先生。不内置密钥，默认不联网不花钱。
struct JarvisBrain {

    static func greeting() -> String {
        let hour = Calendar.current.component(.hour, from: Date())
        let part: String
        switch hour {
        case 5..<9: part = "早上好"
        case 9..<12: part = "上午好"
        case 12..<14: part = "中午好"
        case 14..<18: part = "下午好"
        case 18..<23: part = "晚上好"
        default: part = "夜深了"
        }
        return "\(part)，小谢先生。贾维斯已上线，系统运行正常。您说，我来办。"
    }

    static func statusReport() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 EEEE HH:mm"
        let battery = BatteryLevel.text
        return "先生，状态汇报：现在是\(f.string(from: Date()))。\(battery)语音、比价、导航、提醒都待命。付款和发送类动作，我都会先请您确认。"
    }

    /// lastKeyword：上次比价的商品（记住，追问/催促时复用，不把整句当商品）。
    /// awaitingProduct：上一句刚问过「先生，比什么？」，这句大概率就是商品名。
    static func parse(_ raw: String, lastKeyword: String = "", awaitingProduct: Bool = false) -> JarvisAction {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        if text.contains("状态") || text.contains("汇报") || text.contains("系统") {
            return .statusReport
        }
        // 学习记忆：记住偏好，本地存
        if text.contains("你记得") || text.contains("记着什么") || text.contains("我的偏好") {
            return .recallMemory
        }
        if text.contains("记住"), !text.contains("提醒") {
            let body = clean(text, removing: ["帮我", "请", "记住", "记一下"])
            if !body.isEmpty { return .remember(text: body) }
        }
        if text.contains("几点") || text.contains("现在时间") || text.contains("今天几号") || text.contains("星期几") {
            let f = DateFormatter()
            f.locale = Locale(identifier: "zh_CN")
            f.dateFormat = "M月d日 EEEE，现在 HH:mm"
            return .replyOnly("先生，今天是\(f.string(from: Date()))。")
        }
        if text.contains("你好") || text.contains("贾维斯") && text.count <= 6 {
            return .replyOnly(greeting())
        }
        // 比价追问：「你帮我比价了没有啊」是催进度，不是新商品，绝不当关键词
        if isPriceFollowUp(text) {
            return .priceFollowUp(keyword: lastKeyword)
        }
        // 刚问过「比什么」，这句就是商品名（除非他改主意或换了别的指令）
        if awaitingProduct {
            if text.contains("算了") || text.contains("不用") || text.contains("取消") {
                return .replyOnly("好的，先生，那先不比了。")
            }
            let otherIntent = ["打开", "天气", "导航", "提醒", "状态", "汇报", "打电话", "短信", "翻译", "搜索", "搜一下"]
            if !otherIntent.contains(where: { text.contains($0) }) {
                if let kw = extractProduct(text) { return .priceCompare(keyword: kw) }
                return .priceAsk
            }
        }
        // 天气
        if text.contains("天气") {
            var city = clean(text, removing: ["帮我", "看看", "查一下", "查", "今天", "明天", "的天气", "天气", "怎么样"])
            if city == "外面" || city == "现在" { city = "" }
            return .weather(city: city)
        }
        // 导航
        for key in ["导航去", "导航到", "带我去", "怎么去"] where text.contains(key) {
            let place = clean(text, removing: ["帮我", key, "导航"])
            if !place.isEmpty { return .navigate(place: place) }
        }
        // 提醒
        if text.contains("提醒我") || text.hasPrefix("提醒") {
            let title = clean(text, removing: ["帮我", "提醒我", "提醒", "记一下"])
            if !title.isEmpty { return .reminder(title: title) }
            return .replyOnly("先生，提醒您什么？说给我听。")
        }
        // 备忘
        if text.contains("备忘") || text.contains("记下来") || text.contains("记一下") {
            let body = clean(text, removing: ["帮我", "备忘录", "备忘", "记下来", "记一下"])
            return .note(text: body)
        }
        // 翻译
        if text.contains("翻译") {
            let body = clean(text, removing: ["帮我", "翻译一下", "翻译", "成中文", "成英文"])
            if !body.isEmpty { return .translate(text: body) }
            return .openApp(name: "翻译", url: URL(string: "translate://")!)
        }
        // 比价 / 买东西：只搜只比。先提取商品名，提取不到复用上次的，再没有就问。
        if text.contains("比价") || text.contains("比一下价") || text.contains("多少钱") || text.contains("买") {
            if let kw = extractProduct(text) { return .priceCompare(keyword: kw) }
            if !lastKeyword.isEmpty { return .priceCompare(keyword: lastKeyword) }
            return .priceAsk
        }
        // 打电话
        if text.contains("打电话") || text.contains("拨打") {
            let digits = text.filter { $0.isNumber }
            if digits.count >= 5 { return .call(number: digits) }
            return .replyOnly("先生，打给谁？把号码说给我。")
        }
        // 发短信
        if text.contains("发短信") || text.contains("短信") {
            let digits = text.filter { $0.isNumber }
            if digits.count >= 5 {
                let body = clean(text, removing: ["发短信给", "发短信", "短信", digits, "说"])
                return .sms(number: digits, body: body)
            }
            return .replyOnly("先生，短信发给谁？号码和内容一起说给我。")
        }
        // 快捷指令
        if text.hasPrefix("运行") || text.contains("快捷指令") {
            let name = clean(text, removing: ["运行", "快捷指令", "打开"])
            if !name.isEmpty { return .runShortcut(name: name, input: "") }
        }
        // 打开软件（也认不带「打开」的：说「微信」就开）
        if text.contains("打开") || text.contains("开一下") || text.contains("启动") || text.count <= 8 {
            if let action = KnownApps.match(text) { return action }
            if text.contains("打开") || text.contains("开一下") || text.contains("启动") {
                let name = clean(text, removing: ["帮我", "打开", "开一下", "启动"])
                return .replyOnly("先生，「\(name)」我还不会开。微信、淘宝、京东、抖音、美团、B站这些我都可以。")
            }
        }
        // 新闻：自己查自己总结播报，不只打开网页
        if text.contains("新闻") || text.contains("热点") || text.contains("头条") {
            var topic = clean(text, removing: ["帮我", "看看", "看", "查一下", "查", "今天", "最新", "的新闻", "新闻", "热点", "头条", "有什么"])
            if topic.isEmpty { topic = "今日要闻" }
            return .news(topic: topic)
        }
        // 搜索
        if text.contains("搜") || text.contains("查一下") || text.contains("查查") {
            let kw = clean(text, removing: ["帮我", "搜一下", "搜索", "搜", "查一下", "查查", "查"])
            if !kw.isEmpty { return .webSearch(keyword: kw) }
        }
        return .replyOnly("__UNKNOWN__")
    }

    static let unknownReply = "先生，这句我还没听懂。您可以说：打开微信、帮我比价耳机、导航去机场、提醒我买牛奶、今天天气怎么样。"

    /// 追问句：「比价了没有」「比完了吗」「结果怎么样了」——问的是进度，不是商品。
    private static func isPriceFollowUp(_ text: String) -> Bool {
        let aboutPrice = text.contains("比价") || text.contains("比了") || text.contains("价格")
        let asking = ["没有", "了吗", "了没", "怎么样", "结果", "好了吗", "打开了吗", "打开了没"]
            .contains { text.contains($0) }
        return aboutPrice && asking
    }

    /// 从一句话里提取商品名。口水话、催促话全剥掉；剥完没剩货或还像整句话，返回 nil。
    /// 例：「行你去帮我比价去吧」→ nil（复用上次/发问）；「帮我比价蓝牙耳机」→「蓝牙耳机」。
    static func extractProduct(_ text: String) -> String? {
        // 还带着疑问/否定，多半不是商品名
        if ["没有", "怎么", "为什么", "是不是", "能不能", "可以吗", "了吗"].contains(where: { text.contains($0) }) {
            return nil
        }
        var kw = clean(text, removing: [
            // 比价/购买动词
            "比一下价", "比比价", "比价", "价格", "多少钱", "多少", "哪个便宜", "便宜一点", "便宜点", "便宜",
            "我想买", "我要买", "想买", "要买", "买一个", "买个", "买一台", "买台", "买",
            "搜一下", "搜索", "查一下", "看看", "看一下", "找一下", "找找",
            // 催促/口水话
            "贾维斯", "先生", "麻烦你", "麻烦", "帮我", "给我", "替我", "请你", "请",
            "赶紧", "赶快", "快点", "快去", "快", "去吧", "去", "来",
            "行不行", "行了", "行", "好的", "好", "嗯", "哦",
            "这个", "那个", "就是", "就", "是",
            "你", "您", "我", "他", "她", "一下", "一个", "一款", "个", "的", "了", "吧", "啊", "呀", "呢", "嘛", "啦", "哦",
        ])
        kw = kw.trimmingCharacters(in: CharacterSet(charactersIn: "，。,.！!？? 　"))
        // 剩下的还太长或还含句子成分，就不硬猜，交给发问/复用上次
        guard !kw.isEmpty, kw.count <= 20 else { return nil }
        if ["帮", "去", "想", "要", "给", "让", "说"].contains(where: { kw.contains($0) }) { return nil }
        return kw
    }

    private static func clean(_ text: String, removing words: [String]) -> String {
        var t = text
        for w in words where !w.isEmpty { t = t.replacingOccurrences(of: w, with: "") }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: "，。,. 　"))
    }
}

import UIKit
enum BatteryLevel {
    static var text: String {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let level = UIDevice.current.batteryLevel
        if level < 0 { return "" }
        return "手机电量 \(Int(level * 100))%。"
    }
}

/// 大模型通道预置：默认火山方舟 DeepSeek V3（小谢的 50 万免费额度）。
/// 设置里一键选通道，只填一次密钥；密钥只存本机钥匙串，绝不进代码仓库。
struct ModelChannel: Identifiable {
    let id: String
    let name: String
    let baseURL: String
    let model: String
    let note: String

    static let presets: [ModelChannel] = [
        ModelChannel(id: "ark-deepseek-v3", name: "火山方舟 · DeepSeek V3（默认，免费额度）",
                     baseURL: "https://ark.cn-beijing.volces.com/api/v3",
                     model: "deepseek-v3-241226",
                     note: "用您方舟的免费额度，只填密钥。若报模型不存在，把模型名改成方舟控制台里的模型 ID 或 ep- 开头的接入点。"),
        ModelChannel(id: "ark-doubao", name: "火山方舟 · 豆包",
                     baseURL: "https://ark.cn-beijing.volces.com/api/v3",
                     model: "doubao-seed-1-6-251015",
                     note: "同样走方舟免费额度，密钥和上面同一个。"),
        ModelChannel(id: "zhipu", name: "智谱 GLM",
                     baseURL: "https://open.bigmodel.cn/api/paas/v4",
                     model: "glm-4-flash",
                     note: "智谱免费模型，填智谱密钥。"),
        ModelChannel(id: "kimi", name: "Kimi",
                     baseURL: "https://api.moonshot.cn/v1",
                     model: "moonshot-v1-8k",
                     note: "填 Kimi 密钥。"),
        ModelChannel(id: "custom", name: "自定义（OpenAI 兼容）",
                     baseURL: "", model: "",
                     note: "自己填接口地址和模型名。"),
    ]

    static var `default`: ModelChannel { presets[0] }
}

/// 大模型客户端：OpenAI 兼容 /chat/completions。闲聊、问答、听不懂的全走它，管家式回答。
struct ModelClient {
    var baseURL: String
    var apiKey: String
    var model: String

    var isConfigured: Bool { !baseURL.isEmpty && !apiKey.isEmpty && !model.isEmpty }

    /// history：最近几轮 (是否用户, 内容)，让它记得上下文。
    func ask(_ prompt: String, history: [(Bool, String)] = [], memory: String = "") async throws -> String {
        var lastError: Error = NetError.badResponse
        for candidate in modelCandidates {
            do {
                return try await askOnce(prompt, history: history, memory: memory, modelName: candidate)
            } catch {
                lastError = error
                // 模型名不对才换下一个候选；密钥/网络问题直接报
                if case ModelError.modelNotFound = error { continue }
                throw error
            }
        }
        throw lastError
    }

    /// 方舟上 DeepSeek V3 的模型 ID 有几个版本，预置的若不对自动换着试，省得先生折腾。
    private var modelCandidates: [String] {
        var list = [model]
        if baseURL.contains("volces.com"), model.hasPrefix("deepseek-v3") {
            for alt in ["deepseek-v3-250324", "deepseek-v3-241226", "deepseek-v3"] where !list.contains(alt) {
                list.append(alt)
            }
        }
        return list
    }

    private func askOnce(_ prompt: String, history: [(Bool, String)], memory: String, modelName: String) async throws -> String {
        let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let url = URL(string: base + "/chat/completions") else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 45
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        var messages: [[String: String]] = [[
            "role": "system",
            "content": "你是贾维斯，钢铁侠的智能管家，正在为小谢先生服务。用中文回答，称呼他为先生，简短、靠谱、有分寸，带一点英式管家的幽默和调侃但不油腻，一般不超过150字。懂上下文，接着上文聊。不知道就如实说不知道，不编造价格、新闻和事实。涉及付款、删除、发送消息，只给建议，等本人确认。",
        ]]
        if !memory.isEmpty {
            messages.append(["role": "system", "content": "先生让你记住的偏好和事：\(memory)。回答时自然用上，不要逐条复述。"])
        }
        for (fromUser, text) in history.suffix(6) {
            messages.append(["role": fromUser ? "user" : "assistant", "content": text])
        }
        messages.append(["role": "user", "content": prompt])
        let body: [String: Any] = ["model": modelName, "messages": messages, "temperature": 0.7]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if status != 200 {
            let msg = ((json?["error"] as? [String: Any])?["message"] as? String) ?? "HTTP \(status)"
            if status == 404 || msg.contains("not found") || msg.contains("不存在") || msg.contains("InvalidEndpoint") {
                throw ModelError.modelNotFound(msg)
            }
            if status == 401 || status == 403 {
                throw ModelError.badKey
            }
            throw ModelError.server(msg)
        }
        let choices = json?["choices"] as? [[String: Any]]
        let message = choices?.first?["message"] as? [String: Any]
        guard let content = message?["content"] as? String, !content.isEmpty else {
            throw ModelError.server("模型没回话")
        }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum ModelError: LocalizedError {
    case modelNotFound(String)
    case badKey
    case server(String)
    var errorDescription: String? {
        switch self {
        case .modelNotFound:
            return "先生，模型名对不上。去设置里把模型名改成方舟控制台里的模型 ID，或 ep- 开头的接入点，再试。"
        case .badKey:
            return "先生，密钥没通过。去设置里检查一下填的密钥对不对。"
        case .server(let m):
            return "先生，大模型那边没通：\(m)"
        }
    }
}
