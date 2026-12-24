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

    static func parse(_ raw: String) -> JarvisAction {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        if text.contains("状态") || text.contains("汇报") || text.contains("系统") {
            return .replyOnly(statusReport())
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
        // 比价 / 买东西：只搜只比
        for key in ["比价", "多少钱", "买"] where text.contains(key) {
            let kw = clean(text, removing: ["帮我", "比价", "多少钱", "买一个", "买个", "买", "看看", "搜一下", "搜索", "哪个便宜"])
            if !kw.isEmpty { return .priceCompare(keyword: kw) }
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
        // 搜索
        if text.contains("搜") || text.contains("查一下") || text.contains("查查") {
            let kw = clean(text, removing: ["帮我", "搜一下", "搜索", "搜", "查一下", "查查", "查"])
            if !kw.isEmpty { return .webSearch(keyword: kw) }
        }
        return .replyOnly("__UNKNOWN__")
    }

    static let unknownReply = "先生，这句我还没听懂。您可以说：打开微信、帮我比价耳机、导航去机场、提醒我买牛奶、今天天气怎么样。"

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

/// 模型通道（可选）：填了才用。OpenAI 兼容 /chat/completions，密钥只存本机。
struct ModelClient {
    var baseURL: String
    var apiKey: String
    var model: String

    var isConfigured: Bool { !baseURL.isEmpty && !apiKey.isEmpty && !model.isEmpty }

    func ask(_ prompt: String) async throws -> String {
        let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let url = URL(string: base + "/chat/completions") else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": "你是贾维斯，钢铁侠的智能管家。用中文简短回答，称呼用户为先生。涉及付款、删除、发送消息，只给建议，等本人确认。"],
                ["role": "user", "content": prompt],
            ],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: req)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let choices = json?["choices"] as? [[String: Any]]
        let message = choices?.first?["message"] as? [String: Any]
        return (message?["content"] as? String) ?? "先生，模型没回话，检查一下设置里的通道。"
    }
}
