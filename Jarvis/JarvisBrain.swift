import Foundation

/// 大脑：本地规则先听懂常用指令（离线、免费、快）；听不懂再送模型通道。
/// 管家式回复，称呼先生。不内置密钥，默认不联网不花钱。
struct JarvisBrain {

    /// 只在他主动打招呼时回一句；打开软件不问候（ContentView 已取消上线播报）。
    static func greeting() -> String {
        // 每次都同一句最像机器，按分钟轮换几句真人说法
        let lines = ["在呢，先生。您说。", "先生，我在听。", "嗯，您说，我听着呢。", "来了，先生。什么事？"]
        return lines[Calendar.current.component(.minute, from: Date()) % lines.count]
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

        // 状态汇报：只认明确说法，裸「系统/状态/汇报」不触发（「系统更新了怎么办」交大模型）
        if ["状态汇报", "汇报状态", "系统状态", "汇报一下", "状态报告", "报告状态", "现在状态", "当前状态"]
            .contains(where: { text.contains($0) }) {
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
        if (text.contains("几点") || text.contains("现在时间") || text.contains("今天几号") || text.contains("星期几"))
            && text.count <= 10 {
            let f = DateFormatter()
            f.locale = Locale(identifier: "zh_CN")
            f.dateFormat = "M月d日 EEEE，现在 HH:mm"
            return .replyOnly("先生，今天是\(f.string(from: Date()))。")
        }
        // 问候：只在短句问候时本地回；「你好，我想问个事…」这类长句交大模型
        if (text.contains("你好") || text.contains("您好") || text.contains("贾维斯")) && isShortGreeting(text) {
            return .replyOnly(greeting())
        }
        // 微信发消息：「给小伟发微信说…」「打开微信给小伟发消息…」
        // 必须排在比价/打开软件前面，免得内容里的「多少钱/打开」把指令截走
        if let action = parseWechatMessage(text) { return action }
        // 比价追问：「你帮我比价了没有啊」是催进度，不是新商品，绝不当关键词
        if isPriceFollowUp(text) {
            return .priceFollowUp(keyword: lastKeyword)
        }
        // 刚问过「比什么」，这句就是商品名（除非他改主意或换了别的指令）
        if awaitingProduct {
            if text.contains("算了") || text.contains("不用") || text.contains("取消") {
                return .replyOnly("好的，先生，那先不比了。")
            }
            let otherIntent = ["打开", "天气", "导航", "提醒", "状态", "汇报", "系统", "你好", "怎么办", "划算", "值得", "为什么", "打电话", "短信", "微信", "翻译", "搜索", "搜一下"]
            if !otherIntent.contains(where: { text.contains($0) }) {
                if let kw = extractProduct(text) { return .priceCompare(keyword: kw) }
                return .priceAsk
            }
        }
        // 天气：明确查天气才本地；「天气这么好出去玩吧」这类闲聊交大模型
        if text.contains("天气") && isWeatherQuery(text) {
            var city = clean(text, removing: ["帮我", "看看", "看一下", "查一下", "查查", "查", "今天", "明天", "后天",
                                              "预报", "多少度", "会下雨吗", "下雨吗", "的天气", "天气", "怎么样"])
            if city == "外面" || city == "现在" { city = "" }
            return .weather(city: city)
        }
        // 导航
        for key in ["导航去", "导航到", "带我去", "怎么去"] where text.contains(key) {
            let place = clean(text, removing: ["帮我", key, "导航"])
            if !place.isEmpty { return .navigate(place: place) }
        }
        // 提醒：顺带解析今天/明天/后天 + 上午下午晚上 + X点Y分，时间词从标题里剥掉
        if text.contains("提醒我") || text.hasPrefix("提醒") {
            let raw = clean(text, removing: ["帮我", "提醒我一下", "提醒一下", "提醒我", "提醒", "记一下"])
            let (title, due) = parseReminderTime(raw)
            if !title.isEmpty { return .reminder(title: title, due: due) }
            return .replyOnly("先生，提醒您什么？说给我听。")
        }
        // 备忘
        if text.contains("备忘") || text.contains("记下来") || text.contains("记一下") {
            let body = clean(text, removing: ["帮我", "备忘录", "备忘", "记下来", "记一下"])
            return .note(text: body)
        }
        // 翻译交大模型内部译完直接说，不跳外部翻译网页（更智能也不用来回切）；
        // 只有明确说「打开翻译」才开翻译软件（走下面打开软件匹配）
        if text.contains("翻译") && !text.contains("打开") {
            return .replyOnly("__UNKNOWN__")
        }
        // 比价：含比价/多少钱/哪个便宜才明确比价；裸「买」只在「买+明确商品、短句、无疑问词」时比价。
        // 「我想买房怎么办」「买这个划算吗」是问意见，交大模型，不比价。
        let explicitPrice = ["比价", "比一下价", "比比价", "多少钱", "哪个便宜"]
            .contains(where: { text.contains($0) })
        if explicitPrice {
            if let kw = extractProduct(text) { return .priceCompare(keyword: kw) }
            if !lastKeyword.isEmpty { return .priceCompare(keyword: lastKeyword) }
            return .priceAsk
        }
        if text.contains("买") {
            let askingAdvice = ["怎么", "为什么", "能不能", "值得", "划算吗", "好不好", "怎么办",
                                "该不该", "要不要", "好吗", "买了", "买过", "买的"]
                .contains(where: { text.contains($0) })
            if !askingAdvice && text.count <= 14 {
                if let kw = extractProduct(text), kw != "东西" {
                    return .priceCompare(keyword: kw)
                }
                if text.count <= 6 { return .priceAsk }
            }
            // 其余带「买」的句子落到下面，最终交大模型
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
        // 打开软件：带「打开/启动」时包含匹配+长名优先；
        // 不带时只认整句就是软件名（可带语气尾巴），「微信上有人骂我」不许开微信，交大模型。
        if text.contains("打开") || text.contains("开一下") || text.contains("启动") {
            // 只有明确说「打开京东/淘宝/拼多多」才跳外部；带商品就打开那家搜索页
            for site in PriceSites.allCases where text.contains(site.rawValue) {
                let kw = extractProduct(text) ?? (lastKeyword.isEmpty ? nil : lastKeyword)
                if let kw, let url = site.searchURL(kw) {
                    return .openApp(name: "\(site.rawValue)搜索「\(kw)」", url: url)
                }
                break
            }
            if let action = KnownApps.match(text) { return action }
            // 不认识的软件名交大模型判断：可能是听错了、也可能是别的说法，
            // 让它结合上下文回应，比本地硬报一串名单更像真人
            return .replyOnly("__UNKNOWN__")
        }
        if let action = KnownApps.matchExact(text) { return action }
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

    static let unknownReply = "先生，这句我没听清，您再说一遍。"

    /// 微信发消息解析。认这几种说法：
    /// 「给小伟发微信说我到了」「给小伟发个微信：我到了」
    /// 「打开微信给小伟发消息说我到了」「微信上给小伟发我到了」
    /// 「给小伟微信说我到了」。联系人或内容缺一也能认，内容空时上层会问一句。
    /// 「微信上有人骂我」这类没「给…发」的句子不认，交大模型。
    private static func parseWechatMessage(_ text: String) -> JarvisAction? {
        guard text.contains("微信") else { return nil }
        let patterns = [
            "^(?:帮我|请)?(?:打开微信[，。,、]?)?给(.+?)发(?:个|条)?微信(?:消息)?(?:说|告诉他|告诉她)?[：:，。,、]?(.*)$",
            "^(?:帮我|请)?(?:打开微信[，。,、]?)?给(.+?)发(?:个|条)?(?:微信)?消息(?:说)?[：:，。,、]?(.*)$",
            "^(?:帮我|请)?微信(?:上|里)?给(.+?)发(?:个|条)?(?:消息)?(?:说)?[：:，。,、]?(.*)$",
            "^(?:帮我|请)?给(.+?)微信(?:上|里)?(?:说|发)[：:，。,、]?(.*)$",
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let ns = text as NSString
            guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
                  m.numberOfRanges >= 3 else { continue }
            var contact = ns.substring(with: m.range(at: 1))
                .trimmingCharacters(in: CharacterSet(charactersIn: "，。,.！!？? 　"))
            for tail in ["的微信", "微信"] where contact.hasSuffix(tail) && contact.count > tail.count {
                contact = String(contact.dropLast(tail.count))
            }
            var body = ns.substring(with: m.range(at: 2))
                .trimmingCharacters(in: CharacterSet(charactersIn: "，。,. 　"))
            body = body.trimmingCharacters(in: CharacterSet(charactersIn: "“”\"'「」"))
            // 联系人太长多半是误认（整句话），不硬套
            guard !contact.isEmpty, contact.count <= 12 else { continue }
            // 红包/转账是付款，不当普通消息，交大模型说明白由本人操作
            if body.hasPrefix("红包") || body.hasPrefix("转账") { return nil }
            return .wechatMessage(contact: contact, body: body)
        }
        return nil
    }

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
        if ["没有", "怎么", "为什么", "是不是", "能不能", "可以吗", "了吗", "划算", "值得", "怎么办", "好不好"].contains(where: { text.contains($0) }) {
            return nil
        }
        var kw = clean(text, removing: [
            // 比价/购买动词
            "比一下价", "比比价", "比价", "价格", "多少钱", "多少", "哪个便宜", "便宜一点", "便宜点", "便宜",
            "我想买", "我要买", "想买", "要买", "买一个", "买个", "买一台", "买台", "买",
            "搜一下", "搜索", "查一下", "看看", "看一下", "找一下", "找找", "找一款", "找一个", "找",
            "三方比价", "三家比价", "三方", "三家", "告诉我答案", "告诉答案", "告诉我", "告诉", "答案",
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

    /// 短句问候：≤8 字；或以你好/贾维斯开头且不带其他意图。长句带事的一律交大模型。
    private static func isShortGreeting(_ text: String) -> Bool {
        // 带明确事由的（问事、想买、打开…）哪怕短也不算纯问候，交大模型
        let strongIntent = ["问", "想", "帮", "打开", "买", "提醒", "导航", "怎么", "什么", "查", "搜"]
        if strongIntent.contains(where: { text.contains($0) }) { return false }
        if text.count <= 8 { return true }
        guard text.hasPrefix("你好") || text.hasPrefix("您好") || text.hasPrefix("贾维斯") else { return false }
        let otherIntent = ["问", "帮", "打开", "启动", "天气", "买", "比价", "提醒", "导航", "查", "搜",
                           "怎么", "为什么", "什么", "能不能", "可以", "想", "要", "打电话", "短信",
                           "翻译", "新闻", "多少钱", "吗", "？", "?"]
        return !otherIntent.contains(where: { text.contains($0) })
    }

    /// 明确查天气：带查/怎么样/预报/多少度/下雨/今天明天等，或整句就是「(城市)天气」。
    private static func isWeatherQuery(_ text: String) -> Bool {
        let markers = ["查", "怎么样", "预报", "多少度", "下雨", "下雪", "今天", "明天", "后天",
                       "现在", "外面", "冷不冷", "热不热", "气温", "温度", "带伞"]
        if markers.contains(where: { text.contains($0) }) { return true }
        let stripped = text.trimmingCharacters(in: CharacterSet(charactersIn: "，。,.！!？? 　"))
        return stripped.hasSuffix("天气") && stripped.count <= 6
    }

    /// 提醒时间解析：今天/明天/后天/大后天、上午/下午/晚上/中午、X点Y分/半（阿拉伯+中文数字）。
    /// 时间词从标题剥掉；今天时间已过顺延明天；只说明天（及后天/大后天）没说几点默认 9:00；
    /// 没任何时间词 due=nil，保持旧行为。
    private static func parseReminderTime(_ raw: String) -> (title: String, due: Date?) {
        var title = raw
        var dayOffset: Int? = nil
        if title.contains("大后天") { dayOffset = 3 }
        else if title.contains("后天") { dayOffset = 2 }
        else if title.contains("明天") || title.contains("明早") || title.contains("明晚") { dayOffset = 1 }
        else if title.contains("今天") || title.contains("今晚") || title.contains("今早") { dayOffset = 0 }

        // 时段：明晚/今晚算晚上，明早/今早算早上
        var isPM = false
        var isNoon = false
        if ["下午", "晚上", "傍晚", "夜里", "明晚", "今晚"].contains(where: { title.contains($0) }) { isPM = true }
        if title.contains("中午") { isNoon = true }

        // X点Y分 / X点半 / X:MM
        var hour: Int? = nil
        var minute = 0
        let num = "([0-9]{1,2}|[一二两三四五六七八九十]{1,3})"
        let patterns = [
            num + "\\s*点\\s*(半|([0-9]{1,2}|[一二三四五六七八九十]{1,3})\\s*分?)?",
            "([0-9]{1,2})\\s*[:：]\\s*([0-9]{2})",
        ]
        for (idx, pattern) in patterns.enumerated() {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let ns = title as NSString
            guard let m = regex.firstMatch(in: title, range: NSRange(location: 0, length: ns.length)) else { continue }
            let hourText = ns.substring(with: m.range(at: 1))
            guard let h = parseNumber(hourText), h >= 0, h <= 24 else { continue }
            if idx == 0 {
                if m.range(at: 2).location != NSNotFound {
                    let minText = ns.substring(with: m.range(at: 2))
                    if minText == "半" { minute = 30 }
                    else if m.range(at: 3).location != NSNotFound,
                            let mi = parseNumber(ns.substring(with: m.range(at: 3))), mi < 60 {
                        minute = mi
                    }
                }
            } else {
                guard let mi = Int(ns.substring(with: m.range(at: 2))), mi < 60 else { continue }
                minute = mi
            }
            hour = h
            title = ns.replacingCharacters(in: m.range, with: "")
            break
        }

        guard dayOffset != nil || hour != nil else {
            return (title.trimmingCharacters(in: CharacterSet(charactersIn: "，。,. 　")), nil)
        }

        // 剥掉日期/时段词（长词在前，避免剥一半）
        for w in ["大后天", "后天", "明天", "今天", "明早", "明晚", "今晚", "今早",
                  "上午", "下午", "晚上", "中午", "早上", "早晨", "凌晨", "傍晚", "夜里",
                  "的时候", "时候"] {
            title = title.replacingOccurrences(of: w, with: "")
        }
        title = title.trimmingCharacters(in: CharacterSet(charactersIn: "，。,.！!？? 　的"))

        let cal = Calendar.current
        let now = Date()
        var offset = dayOffset ?? 0
        let dueHour: Int
        let dueMinute: Int
        if let h = hour {
            var hh = h
            if (isPM || isNoon) && hh < 12 { hh += 12 }
            dueHour = hh
            dueMinute = minute
        } else {
            // 只说了明天/后天/大后天没说几点：默认那天 9:00；只说今天没几点不硬定时间
            guard offset >= 1 else { return (title, nil) }
            dueHour = 9
            dueMinute = 0
        }
        var due = cal.date(bySettingHour: dueHour % 24, minute: dueMinute, second: 0,
                           of: cal.date(byAdding: .day, value: offset, to: cal.startOfDay(for: now)) ?? now) ?? now
        if dueHour == 24 { due = cal.date(byAdding: .day, value: 1, to: due) ?? due }
        // 今天（或没说哪天）的时间已过，顺延明天
        if offset == 0 && due <= now {
            offset = 1
            due = cal.date(byAdding: .day, value: 1, to: due) ?? due
        }
        return (title, due)
    }

    /// 阿拉伯数字或中文数字（一到十二、两、二十五这类）转 Int。
    private static func parseNumber(_ s: String) -> Int? {
        if let v = Int(s) { return v }
        let digits: [Character: Int] = ["零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
                                        "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        if s == "十" { return 10 }
        if s.hasPrefix("十"), s.count == 2, let last = s.last, let v = digits[last] { return 10 + v }
        if s.hasSuffix("十"), s.count == 2, let first = s.first, let v = digits[first] { return v * 10 }
        if s.count == 3 {
            let chars = Array(s)
            if chars[1] == "十", let a = digits[chars[0]], let b = digits[chars[2]] { return a * 10 + b }
        }
        if s.count == 1, let c = s.first { return digits[c] }
        return nil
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

/// 大模型通道预置：默认火山方舟 DeepSeek-V4-Pro 正式版（小谢已开通，各模型各 50 万免费额度）。
/// 设置里一键选通道，只填一次密钥；密钥只存本机钥匙串，绝不进代码仓库。
struct ModelChannel: Identifiable {
    let id: String
    let name: String
    let baseURL: String
    let model: String
    let note: String

    static let presets: [ModelChannel] = [
        // 通道 id 沿用旧值，保住已存钥匙串的密钥，覆盖安装不用重填。
        ModelChannel(id: "ark-deepseek-v3", name: "火山方舟 · DeepSeek-V4-Pro 正式版（默认，免费额度）",
                     baseURL: "https://ark.cn-beijing.volces.com/api/v3",
                     model: "deepseek-v4-pro-ga-260813",
                     note: "已挑您开通里最强的 V4-Pro 正式版作脑子，只填密钥。模型名不用您管：对不上会按 V4-Pro、V4.1-Flash、V4-Flash、GLM-5.2 的顺序自动试，试通了记住。"),
        ModelChannel(id: "ark-doubao", name: "火山方舟 · 豆包",
                     baseURL: "https://ark.cn-beijing.volces.com/api/v3",
                     model: "doubao-seed-2-2-turbo-261215",
                     note: "同样走方舟免费额度，密钥和上面同一个。模型名对不上也会自动换着试、试通记住。"),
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

    var isConfigured: Bool {
        !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// history：最近几轮 (是否用户, 内容)，让它记得上下文。
    func ask(_ prompt: String, history: [(Bool, String)] = [], memory: String = "") async throws -> String {
        try await askResolved(prompt, history: history, memory: memory).answer
    }

    /// 同 ask，但把真正试通的模型名一起带回来，调用方写回设置记住，
    /// 下次直接用它，不再逐个试。0.5 真机报「模型名对不上」就是栽在这里：
    /// 旧候选只有 deepseek-v3 的三个旧 ID，方舟旧版本下线/账号没开通就全灭，
    /// 还让先生去控制台改。0.6 不让先生折腾，自动试到通为止：
    /// 1. 方舟脑子先试最强的 DeepSeek-V4-Pro 正式版（旧版记住的 V3 不抢先）；
    /// 2. 不通就拉方舟官方模型列表（GET /models，账号可见的），
    ///    把已开通的 DeepSeek/GLM 文本模型按强弱顺序逐个试；
    /// 3. 列表拉不到（旧接口/网络问题）就用扩充的静态候选兜底逐个试。
    /// 失败的候选不产生回复、不耗额度；试通的那个就是这次的真回答。
    /// 密钥/额度/网络问题不换候选，直接报，免得白试一圈。
    func askResolved(_ prompt: String, history: [(Bool, String)] = [],
                     memory: String = "") async throws -> (answer: String, modelUsed: String) {
        var queue = staticCandidates
        var tried = Set<String>()
        var discovered = false
        var lastError: Error = NetError.badResponse
        var index = 0
        while index < queue.count {
            let candidate = queue[index]
            index += 1
            if tried.contains(candidate) { continue }
            tried.insert(candidate)
            do {
                let answer = try await askOnce(prompt, history: history, memory: memory, modelName: candidate)
                return (answer, candidate)
            } catch {
                lastError = error
                // 模型名不对/没开通才换下一个候选；密钥/额度/网络问题直接报
                guard case ModelError.modelNotFound = error else { throw error }
                if !discovered {
                    discovered = true
                    // 方舟账号可见的同家族模型排到静态候选前面试（更新、更对账号）
                    let found = await discoverArkModels()
                        .filter { !tried.contains($0) && !queue.contains($0) }
                    queue.insert(contentsOf: found, at: index)
                }
                if tried.count >= 16 { break }   // 上限防久等，正常试几个就通
            }
        }
        throw lastError
    }

    private var isArk: Bool {
        baseURL.lowercased().contains("volces.com")
    }

    /// 静态候选：小谢方舟已开通的模型按强弱排，V4-Pro 正式版最先。
    /// 旧版记住的 deepseek-v3-* 不排第一，免得覆盖安装后还用旧脑子；
    /// ep- 接入点是先生自己定的，只试它一个，不擅自换模型；
    /// 非方舟通道也只试填的那个，不乱试别家的模型名。
    private var staticCandidates: [String] {
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isArk, !cleanModel.hasPrefix("ep-") else { return [cleanModel] }
        let alts: [String]
        if cleanModel.hasPrefix("deepseek") || cleanModel.hasPrefix("glm") {
            alts = ["deepseek-v4-pro-ga-260813",          // DeepSeek-V4-Pro 正式版（最强，默认脑子）
                    "deepseek-v4-1-flash-261214",         // DeepSeek-V4.1-Flash
                    "deepseek-v4-1-flash-261017",
                    "deepseek-v4-1-flash-260910",
                    "deepseek-v4-1-flash-economy-261214", // V4.1-Flash 经济版（同权重，略慢）
                    "deepseek-v4-1-flash-economy-261017",
                    "deepseek-v4-flash-ga-260731",        // DeepSeek-V4-Flash 正式版
                    "deepseek-v4-flash-260425",
                    "glm-5-2-260617",                    // GLM-5.2
                    "glm-5-3-flash-260828",              // GLM-5.3-Flash
                    // 以下旧候选兜底
                    "deepseek-v3-2-251201", "deepseek-v3-1-terminus", "deepseek-v3-1-250821",
                    "deepseek-v3-250324", "deepseek-v3-241226", "deepseek-v3",
                    "deepseek-v3.2", "deepseek-v3.1", "deepseek-chat",
                    "deepseek-v3-2", "deepseek-v3-1"]
        } else if cleanModel.hasPrefix("doubao") {
            // 新 ID 排最前，旧 ID 保留兜底
            alts = ["doubao-seed-2-2-turbo-261215", "doubao-seed-1-6-251015",
                    "doubao-seed-1-6-flash-250715",
                    "doubao-seed-1-6-250615", "doubao-seed-1-6-thinking-250715"]
        } else {
            alts = []
        }
        var list: [String] = []
        // 一律按上面强弱顺序试，当前模型只作兜底补进队尾：
        // 旧版记住的豆包旧 ID 不能抢在新 ID 前面（ep- 接入点已在上面单独返回）
        for alt in alts where !list.contains(alt) { list.append(alt) }
        if !list.contains(cleanModel) { list.append(cleanModel) }
        return list
    }

    /// 拉方舟官方模型列表，挑同家族、能聊天的文本模型。
    /// 列表是「账号可见」，不等于已开通，所以只是候选排序，
    /// 通不通仍以真调用为准；拉不到就返回空，靠静态候选兜底。
    private func discoverArkModels() async -> [String] {
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isArk, !cleanModel.hasPrefix("ep-") else { return [] }
        // DeepSeek/GLM 是同一把方舟密钥、各自 50 万额度，两个家族一起发现、按强弱排
        let families: [String]
        if cleanModel.hasPrefix("deepseek") || cleanModel.hasPrefix("glm") {
            families = ["deepseek", "glm"]
        } else if cleanModel.hasPrefix("doubao") {
            families = ["doubao"]
        } else { return [] }
        let cleanBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = cleanBase.hasSuffix("/") ? String(cleanBase.dropLast()) : cleanBase
        guard let url = URL(string: base + "/models") else { return [] }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        req.setValue("Bearer \(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))",
                     forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = json["data"] as? [[String: Any]] else { return [] }

        // 偏好分：越小越先试，与静态候选同一顺序：
        // V4-Pro 正式版 > V4.1-Flash > V4.1 经济版 > V4-Flash 正式版 > GLM-5.2 > GLM-5.3-Flash > 旧 V3。
        func score(_ id: String) -> Int {
            if families.contains("deepseek") {
                if id.contains("deepseek-v4-pro") { return 0 }
                if id.contains("v4-1-flash") && !id.contains("economy") { return 1 }
                if id.contains("v4-1-flash-economy") { return 2 }
                if id.contains("deepseek-v4-flash") { return 3 }
                if id.contains("glm-5-2") { return 4 }
                if id.contains("glm-5-3-flash") { return 5 }
                if id.contains("glm-5-3") { return 6 }
                if id.contains("glm") { return 7 }
                if id.contains("deepseek-r1") { return 30 }
                if id.contains("v3-2-251201") { return 10 }
                if id.contains("v3-1-terminus") { return 11 }
                if id.contains("deepseek-v3") { return 12 }
                if id.contains("deepseek-chat") { return 13 }
                return 20
            }
            var s = 10
            if id.contains("seed-2") { s = 0 }
            else if id.contains("seed-1-6") { s = 2 }
            else if id.contains("seed-1") { s = 4 }
            if id.contains("thinking") { s += 6 }
            return s
        }

        var picked: [(id: String, score: Int, order: Int)] = []
        for (order, item) in items.enumerated() {
            guard let id = item["id"] as? String, !id.isEmpty else { continue }
            let lower = id.lowercased()
            guard families.contains(where: { lower.hasPrefix($0) }) else { continue }
            // 只挑文本聊天模型：图片/视频/语音/向量等一律不试
            let banned = ["embedding", "seedream", "seedance", "tts", "asr",
                          "audio", "image", "video", "vision", "character"]
            if banned.contains(where: { lower.contains($0) }) { continue }
            if let domain = item["domain"] as? String, !domain.isEmpty, domain != "LLM" { continue }
            if let status = item["status"] as? String, !status.isEmpty,
               status != "Published", status != "Retiring" { continue }
            if let modalities = item["modalities"] as? [String: Any] {
                if let inputs = modalities["input_modalities"] as? [String],
                   !inputs.isEmpty, !inputs.contains("text") { continue }
                if let outputs = modalities["output_modalities"] as? [String],
                   !outputs.isEmpty, !outputs.contains("text") { continue }
            }
            // 已上线排前面，计划下线（仍可调用）排后面
            let retiring = (item["status"] as? String) == "Retiring" ? 100 : 0
            picked.append((id, score(lower) + retiring, order))
        }
        // 同分保持方舟返回顺序（创建时间降序，新的在前）
        picked.sort { ($0.score, $0.order) < ($1.score, $1.order) }
        return Array(picked.prefix(12).map { $0.id })
    }

    /// 真人管家人设：口语、短句、先结论、不念清单、不说 AI 套话。
    /// 当前时间和电量直接喂给它，问时间/电量不用本地规则截胡。
    static func systemPrompt() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月d日 EEEE HH:mm"
        return """
        你是贾维斯，钢铁侠身边的智能管家，现在陪着小谢先生。说话要像真人，不要像 AI。
        现在是\(f.string(from: Date()))。\(BatteryLevel.text)
        规矩：
        1. 口语说话，用短句，像当面聊天。称呼他「先生」，但别每句都喊，喊多了假。
        2. 先说结论，再补一句理由。简单问题一两句说完，别写小作文；他问得细，你再展开。
        3. 不许说「作为AI」「我是一个语言模型」「希望对您有所帮助」「综上所述」这类套话，也不许列一二三四的清单，除非他明确要你列。
        4. 接着上文聊，记住他刚说过什么，「那个」「它」「刚才那个」要听懂指什么，别每句都当新话题。
        5. 有自己的判断和态度，该提醒就提醒，该调侃一句就调侃一句，英式管家那种克制的幽默，别油腻别谄媚。
        6. 听不懂或者拿不准，就自然地反问一句，别硬猜、别编。价格、新闻、事实不知道就直说不知道。
        7. 他让你办事，你先答应下来并说清你会怎么做；付款、删除、发消息这类，等他点头你再动，绝不自作主张。
        8. 回答会被语音念出来，所以别用星号、井号、表格、链接这些书面符号，数字和单位说成人话。
        """
    }

    private func askOnce(_ prompt: String, history: [(Bool, String)], memory: String, modelName: String) async throws -> String {
        let cleanBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = cleanBase.hasSuffix("/") ? String(cleanBase.dropLast()) : cleanBase
        guard let url = URL(string: base + "/chat/completions") else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 35
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        var messages: [[String: String]] = [[
            "role": "system",
            "content": Self.systemPrompt(),
        ]]
        if !memory.isEmpty {
            messages.append(["role": "system", "content": "先生让你记住的偏好和事：\(memory)。回答时自然用上，不要逐条复述。"])
        }
        for (fromUser, text) in history.suffix(12) {
            messages.append(["role": fromUser ? "user" : "assistant", "content": text])
        }
        messages.append(["role": "user", "content": prompt])
        let body: [String: Any] = ["model": modelName, "messages": messages,
                                   "temperature": 0.85, "max_tokens": 700]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if status != 200 {
            let errDict = json?["error"] as? [String: Any]
            let msg = (errDict?["message"] as? String) ?? "HTTP \(status)"
            // error.code 可能是字符串也可能是数字，一并纳入判断（方舟常把原因只写在 code 里）
            let code: String
            if let s = errDict?["code"] as? String { code = s }
            else if let n = errDict?["code"] as? NSNumber { code = n.stringValue }
            else { code = "" }
            let combined = (msg + " " + code).lowercased()
            // 额度：小谢开通的每个模型各有 50 万免费额度，这个用完换下一个候选接着试，
            // 全部试完才报。欠费（账号级）换模型也没用，直接如实报。
            if combined.contains("accountoverdue") || combined.contains("overdue")
                || combined.contains("欠费") {
                throw ModelError.server("方舟那边的额度或余额拦住了，模型没法答")
            }
            let quotaMarkers = ["quota", "balance", "余额", "额度不足", "insufficient"]
            if quotaMarkers.contains(where: { combined.contains($0) }) {
                throw ModelError.modelNotFound(msg)
            }
            // 密钥类错误不换候选模型，直接报（只认明确的密钥错误，
            // 不再把所有 403 都误判成密钥问题，模型没开通也可能回 403）
            let keyMarkers = ["invalidapikey", "invalid api key", "incorrect api key",
                              "api key is invalid", "authenticationerror", "unauthorized",
                              "密钥无效", "密钥错误"]
            if status == 401 || keyMarkers.contains(where: { combined.contains($0) }) {
                throw ModelError.badKey
            }
            // 模型名不对/没开通/不许用模型 ID 直调：换下一个候选自动再试。
            // 方舟常见：InvalidEndpointOrModel.NotFound、ModelNotOpen（账号未开通）、
            // InvalidEndpointOrModel.ModelIDAccessDisabled、UnsupportedModel，
            // 状态码多为 404，也可能 400/403，都按模型问题处理。
            let modelMarkers = ["invalidendpointormodel", "modelnotopen", "unsupportedmodel",
                                "modelidaccessdisabled", "has not activated", "not activated",
                                "does not exist", "invalid model", "unknown model", "no such model",
                                "not found", "notfound", "不存在", "未开通", "没有开通",
                                "invalidendpoint", "model", "endpoint"]
            let looksLikeModel = modelMarkers.contains(where: { combined.contains($0) })
            if status == 404 || ((status == 400 || status == 403) && looksLikeModel) {
                throw ModelError.modelNotFound(msg)
            }
            throw ModelError.server(msg)
        }
        let choices = json?["choices"] as? [[String: Any]]
        let message = choices?.first?["message"] as? [String: Any]
        // content 可能是字符串，也可能是分段数组（新模型常见），两种都认
        let content: String?
        if let s = message?["content"] as? String {
            content = s
        } else if let parts = message?["content"] as? [[String: Any]] {
            content = parts.compactMap { $0["text"] as? String }.joined()
        } else {
            content = nil
        }
        let trimmed = content?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            // 模型通了却没回话（思考型模型常见）：当这个候选不可用，换下一个试
            throw ModelError.modelNotFound("模型没回话")
        }
        return trimmed
    }
}

enum ModelError: LocalizedError {
    case modelNotFound(String)
    case badKey
    case server(String)
    var errorDescription: String? {
        switch self {
        case .modelNotFound:
            // 候选已自动逐个试完仍不通才报这句；绝不让先生去控制台改模型名
            return "先生，方舟的模型我都自动试了一遍，还是没通。不是您填错了，设置先别动，我这边继续查。"
        case .badKey:
            return "先生，密钥没通过。去设置里检查一下填的密钥对不对。"
        case .server(let m):
            return "先生，大模型那边没通：\(m)"
        }
    }
}
