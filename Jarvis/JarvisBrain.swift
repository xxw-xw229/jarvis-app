import Foundation

/// 大脑：先本地规则听懂常用指令（离线、免费、快）；
/// 听不懂的再送模型通道（OpenAI 兼容接口，设置里填地址和密钥，密钥只存本机钥匙串外不上传别处）。
/// 不内置任何密钥，不花钱默认不联网。
struct JarvisBrain {

    static func parse(_ raw: String) -> JarvisAction {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // 比价 / 买东西：只搜只比，下单付款永远本人来
        for key in ["比价", "多少钱", "买"] where text.contains(key) {
            let kw = clean(text, removing: ["帮我", "比价", "多少钱", "买一个", "买个", "买", "看看", "搜一下", "搜索"])
            if !kw.isEmpty { return .priceCompare(keyword: kw) }
        }
        // 打电话
        if text.contains("打电话") || text.contains("拨打") {
            let digits = text.filter { $0.isNumber }
            if digits.count >= 5 { return .call(number: digits) }
            return .replyOnly("打给谁？把号码说给我。")
        }
        // 发短信
        if text.contains("发短信") || text.contains("短信") {
            let digits = text.filter { $0.isNumber }
            if digits.count >= 5 {
                let body = clean(text, removing: ["发短信给", "发短信", "短信", digits, "说"])
                return .sms(number: digits, body: body)
            }
            return .replyOnly("短信发给谁？号码和内容一起说给我。")
        }
        // 快捷指令
        if text.hasPrefix("运行") || text.contains("快捷指令") {
            let name = clean(text, removing: ["运行", "快捷指令", "打开"])
            if !name.isEmpty { return .runShortcut(name: name, input: "") }
        }
        // 打开软件
        if text.contains("打开") || text.contains("开一下") || text.contains("启动") {
            if let action = KnownApps.match(text) { return action }
            let name = clean(text, removing: ["帮我", "打开", "开一下", "启动"])
            return .replyOnly("「\(name)」这个软件我还不会开，先说微信、淘宝、京东、拼多多、抖音这些。")
        }
        // 搜索
        if text.contains("搜") || text.contains("查一下") {
            let kw = clean(text, removing: ["帮我", "搜一下", "搜索", "搜", "查一下", "查"])
            if !kw.isEmpty { return .webSearch(keyword: kw) }
        }
        return .replyOnly("这句我还没听懂。你可以说：打开微信、帮我比价耳机、打电话给号码、发短信。")
    }

    private static func clean(_ text: String, removing words: [String]) -> String {
        var t = text
        for w in words where !w.isEmpty { t = t.replacingOccurrences(of: w, with: "") }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: "，。,. 　"))
    }
}

/// 模型通道（可选）：填了才用。走 OpenAI 兼容 /chat/completions。
struct ModelClient {
    var baseURL: String   // 例：https://ark.cn-beijing.volces.com/api/v3
    var apiKey: String    // 只在本机设置里填，绝不写进代码
    var model: String

    func ask(_ prompt: String) async throws -> String {
        guard let url = URL(string: baseURL + "/chat/completions") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": "你是贾维斯，中文简短回答。涉及付款、删除、发送消息，只给建议，等本人确认。"],
                ["role": "user", "content": prompt],
            ],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: req)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let choices = json?["choices"] as? [[String: Any]]
        let message = choices?.first?["message"] as? [String: Any]
        return (message?["content"] as? String) ?? "模型没回话，检查设置里的通道。"
    }
}
