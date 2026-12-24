import Foundation
import UIKit
import EventKit

/// 能真做的动作：打开软件、打电话、发短信、快捷指令、比价、导航、提醒、翻译等。
/// 全部走苹果公开方式，不碰别的软件内部。付款永远本人确认。
enum JarvisAction {
    case openApp(name: String, url: URL)
    case call(number: String)
    case sms(number: String, body: String)
    case wechatMessage(contact: String, body: String) // 打开微信+复制内容；内部点按打字苹果挡住，不假装已发
    case runShortcut(name: String, input: String)
    case priceCompare(keyword: String)
    case priceAsk                       // 没听清比什么，先问一句
    case priceFollowUp(keyword: String) // 追问进度，报上次商品，不当新比价
    case webSearch(keyword: String)
    case navigate(place: String)
    case weather(city: String)
    case news(topic: String)
    case statusReport
    case remember(text: String)
    case recallMemory
    case reminder(title: String, due: Date?)
    case note(text: String)
    case translate(text: String)
    case replyOnly(String)

    var confirmText: String {
        switch self {
        case .openApp(let name, _): return "好的，先生。正在为您打开\(name)。"
        case .call(let n): return "先生，准备拨打 \(n)，请您确认。"
        case .sms(let n, let b): return "先生，短信已备好，发给 \(n)：\(b)。请您确认发送。"
        case .wechatMessage(let contact, let b):
            if b.isEmpty { return "先生，发给\(contact)什么？把要说的话告诉我。" }
            return "先生，准备打开微信，给\(contact)发：「\(b)」。苹果不让我在微信里面点按打字，我会先把这句复制好，您点开\(contact)的对话粘贴发送就行。我还没发，不假装已发。请您确认打开微信。"
        case .runShortcut(let name, _): return "好的，先生。正在运行快捷指令「\(name)」。"
        case .priceCompare(let k): return "好的，先生。正在为您查「\(k)」三家的价格。只比价，下单付款由您本人确认。"
        case .priceAsk: return "先生，比什么？把商品名说给我，比如耳机。"
        case .priceFollowUp(let k):
            return k.isEmpty
                ? "先生，还没开始比。您说比什么，我马上查。"
                : "先生，上次比的是「\(k)」。您再说一次比价，我按设置里的查价方式重新查。"
        case .webSearch(let k): return "好的，先生。我在内部为您查「\(k)」，查完直接告诉您。"
        case .navigate(let p): return "好的，先生。正在为您导航去\(p)。"
        case .weather(let c): return c.isEmpty ? "好的，先生。正在为您查天气。" : "好的，先生。正在为您查\(c)的天气。"
        case .news(let t): return "好的，先生。正在为您查\(t)。"
        case .statusReport: return "先生，正在汇总状态…"
        case .remember(let t): return "记下了，先生：\(t)。以后我会照这个来。"
        case .recallMemory: return "先生，我记着的都在下面。"
        case .reminder(let t, let due):
            if let due {
                return "好的，先生。已为您记下提醒：\(t)，\(ReminderMaker.describe(due))提醒您。"
            }
            return "好的，先生。已为您记下提醒：\(t)。"
        case .note(let t): return t.isEmpty ? "好的，先生。正在打开备忘录。" : "好的，先生。备忘内容「\(t)」已复制，正在打开备忘录，粘贴即可保存。"
        case .translate(let t): return "好的，先生。正在为您翻译「\(t)」。"
        case .replyOnly(let t): return t
        }
    }

    var needsConfirm: Bool {
        switch self {
        case .sms, .call: return true
        case .wechatMessage(_, let body): return !body.isEmpty  // 发送类先确认；没内容只问一句不弹窗
        default: return false
        }
    }

    @MainActor
    func perform(onFail: @escaping (String) -> Void = { _ in }) {
        func open(_ url: URL?, fail: String) {
            guard let url else { onFail(fail); return }
            UIApplication.shared.open(url) { ok in
                if !ok { Task { @MainActor in onFail(fail) } }
            }
        }
        switch self {
        case .openApp(let name, let url):
            open(url, fail: "先生，\(name)没打开成功，可能还没装这个软件。")
        case .call(let n):
            open(URL(string: "tel://\(n.filter { $0.isNumber || $0 == "+" })"), fail: "先生，电话没拨出去。")
        case .sms(let n, let body):
            let q = body.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            open(URL(string: "sms:\(n.filter { $0.isNumber || $0 == "+" })&body=\(q)"), fail: "先生，短信没打开。")
        case .wechatMessage(_, let body):
            // 尽量直达：内容先复制好再打开微信；微信内部选人/点按/打字/发送
            // 苹果沙盒挡住，贾维斯做不了，绝不假装已发送
            if !body.isEmpty { UIPasteboard.general.string = body }
            open(URL(string: "weixin://"), fail: "先生，微信没打开成功，可能还没装。内容已复制好，您手动打开微信粘贴即可。")
        case .runShortcut(let name, let input):
            var c = URLComponents(string: "shortcuts://run-shortcut")!
            c.queryItems = [URLQueryItem(name: "name", value: name),
                            URLQueryItem(name: "input", value: "text"),
                            URLQueryItem(name: "text", value: input)]
            open(c.url, fail: "先生，快捷指令「\(name)」没跑起来，看看名字对不对。")
        case .priceCompare, .priceAsk, .priceFollowUp, .webSearch:
            // 比价/搜索全在贾维斯内部查完播报（ContentView 异步处理），
            // 默认绝不跳京东/浏览器等外部软件；只有先生明确说「打开」才打开
            break
        case .navigate(let p):
            let q = p.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            if let amap = URL(string: "iosamap://path?sourceApplication=Jarvis&dname=\(q)&dev=0&t=0"),
               UIApplication.shared.canOpenURL(amap) {
                open(amap, fail: "先生，导航没打开。")
            } else {
                open(URL(string: "https://maps.apple.com/?daddr=\(q)"), fail: "先生，导航没打开。")
            }
        case .weather, .news, .statusReport, .remember, .recallMemory:
            // 自己联网查、自己播报（ContentView 异步处理），不打开天气/新闻 App
            break
        case .reminder(let title, let due):
            ReminderMaker.create(title: title, due: due) { ok in
                if !ok { onFail("先生，提醒没记上。去设置里允许贾维斯用提醒事项，再试一次。") }
            }
        case .note(let t):
            if !t.isEmpty { UIPasteboard.general.string = t }
            open(URL(string: "mobilenotes://"), fail: "先生，备忘录没打开。")
        case .translate(let t):
            let q = t.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            open(URL(string: "https://translate.google.com/?sl=auto&tl=zh-CN&text=\(q)&op=translate"), fail: "先生，翻译没打开。")
        case .replyOnly:
            break
        }
    }
}

enum ReminderMaker {
    /// 到期时间说法：「明天9:00」「后天20:30」「12月28日9:00」，确认文案用。
    static func describe(_ due: Date) -> String {
        let cal = Calendar.current
        let days = cal.dateComponents([.day],
                                      from: cal.startOfDay(for: Date()),
                                      to: cal.startOfDay(for: due)).day ?? 0
        let dayText: String
        switch days {
        case 0: dayText = "今天"
        case 1: dayText = "明天"
        case 2: dayText = "后天"
        case 3: dayText = "大后天"
        default:
            let f = DateFormatter()
            f.locale = Locale(identifier: "zh_CN")
            f.dateFormat = "M月d日"
            dayText = f.string(from: due)
        }
        let hour = cal.component(.hour, from: due)
        let minute = cal.component(.minute, from: due)
        return "\(dayText)\(hour):\(String(format: "%02d", minute))"
    }

    /// 权限只首次请求：已授权直接过，已拒绝/受限不重复弹框，只有 notDetermined 才请求。
    /// allowRequest=false 时未授权直接返回 false，绝不弹框（后台/状态汇报用）。
    private static func ensureAccess(store: EKEventStore, allowRequest: Bool) async -> Bool {
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess, .authorized:
            return true
        case .notDetermined:
            guard allowRequest else { return false }
            return await withCheckedContinuation { cont in
                store.requestFullAccessToReminders { ok, _ in cont.resume(returning: ok) }
            }
        default:
            return false
        }
    }

    /// 未完成待办（标题, 到期时间），状态汇报和主动提醒用。没授权返回空。
    /// allowRequest=false 时不弹权限框；true 时也只在首次（notDetermined）请求。
    static func upcoming(allowRequest: Bool) async -> [(String, Date?)] {
        let store = EKEventStore()
        guard await ensureAccess(store: store, allowRequest: allowRequest) else { return [] }
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        return await withCheckedContinuation { cont in
            store.fetchReminders(matching: predicate) { reminders in
                let items = (reminders ?? []).map { r in
                    (r.title ?? "待办", r.dueDateComponents.flatMap { Calendar.current.date(from: $0) })
                }.sorted { ($0.1 ?? .distantFuture) < ($1.1 ?? .distantFuture) }
                cont.resume(returning: items)
            }
        }
    }

    /// 建提醒：due 非空时写入到期时间并加闹铃，到点真提醒。权限同理只在首次请求。
    static func create(title: String, due: Date?, done: @escaping @MainActor (Bool) -> Void) {
        let store = EKEventStore()
        Task { @MainActor in
            guard await ensureAccess(store: store, allowRequest: true),
                  let cal = store.defaultCalendarForNewReminders() else { done(false); return }
            let r = EKReminder(eventStore: store)
            r.title = title
            r.calendar = cal
            if let due {
                r.dueDateComponents = Calendar.current.dateComponents(
                    [.year, .month, .day, .hour, .minute], from: due)
                r.addAlarm(EKAlarm(absoluteDate: due))
            }
            do { try store.save(r, commit: true); done(true) } catch { done(false) }
        }
    }
}

enum PriceSites: String, CaseIterable {
    case jd = "京东"
    case taobao = "淘宝"
    case pinduoduo = "拼多多"

    var icon: String {
        switch self {
        case .jd: return "cart.fill"
        case .taobao: return "bag.fill"
        case .pinduoduo: return "tag.fill"
        }
    }

    func searchURL(_ keyword: String) -> URL? {
        let q = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        switch self {
        case .jd: return URL(string: "https://search.jd.com/Search?keyword=\(q)")
        case .taobao: return URL(string: "https://s.taobao.com/search?q=\(q)")
        case .pinduoduo: return URL(string: "https://mobile.yangkeduo.com/search_result.html?search_key=\(q)")
        }
    }

    @MainActor
    func openSearch(_ keyword: String) {
        if let url = searchURL(keyword) { UIApplication.shared.open(url) }
    }
}

enum KnownApps {
    static let table: [(names: [String], display: String, url: String)] = [
        (["微信"], "微信", "weixin://"),
        (["淘宝"], "淘宝", "taobao://"),
        (["京东"], "京东", "openapp.jdmobile://"),
        (["拼多多"], "拼多多", "pinduoduo://"),
        (["抖音"], "抖音", "snssdk1128://"),
        (["小红书"], "小红书", "xhsdiscover://"),
        (["支付宝"], "支付宝", "alipay://"),
        (["高德"], "高德地图", "iosamap://"),
        (["百度地图"], "百度地图", "baidumap://"),
        (["地图"], "地图", "https://maps.apple.com/"),
        (["相机"], "相机", "camera://"),
        (["设置"], "设置", UIApplication.openSettingsURLString),
        (["QQ音乐"], "QQ音乐", "qqmusic://"),
        (["网易云"], "网易云音乐", "orpheus://"),
        (["音乐"], "音乐", "music://"),
        (["哔哩哔哩", "B站", "b站"], "哔哩哔哩", "bilibili://"),
        (["美团"], "美团", "imeituan://"),
        (["饿了么"], "饿了么", "eleme://"),
        (["滴滴"], "滴滴出行", "diditaxi://"),
        (["闲鱼"], "闲鱼", "fleamarket://"),
        (["微博"], "微博", "sinaweibo://"),
        (["知乎"], "知乎", "zhihu://"),
        (["快手"], "快手", "kwai://"),
        (["QQ"], "QQ", "mqq://"),
        (["备忘录"], "备忘录", "mobilenotes://"),
        (["提醒事项", "提醒"], "提醒事项", "x-apple-reminder://"),
        (["日历"], "日历", "calshow://"),
        (["时钟", "闹钟"], "时钟", "clock-alarm://"),
        (["照片", "相册"], "照片", "photos-redirect://"),
        (["天气"], "天气", "weather://"),
        (["翻译"], "翻译", "translate://"),
        (["浏览器", "Safari", "safari"], "浏览器", "https://www.baidu.com"),
        (["小火箭", "Shadowrocket"], "小火箭", "shadowrocket://"),
        (["TikTok", "tiktok"], "TikTok", "snssdk1180://"),
    ]

    /// 包含匹配+长名优先：「打开微信」「启动QQ音乐」用。
    static func match(_ text: String) -> JarvisAction? {
        let sorted = table.sorted { ($0.names.map(\.count).max() ?? 0) > ($1.names.map(\.count).max() ?? 0) }
        for entry in sorted where entry.names.contains(where: { text.contains($0) }) {
            if let url = URL(string: entry.url) {
                return .openApp(name: entry.display, url: url)
            }
        }
        return nil
    }

    /// 整句精确匹配：不带「打开/启动」时用。整句就是软件名（可带吧/啊/一下等语气尾巴）才开，
    /// 「微信上有人骂我」这种句子里提到软件名不算。
    static func matchExact(_ text: String) -> JarvisAction? {
        var core = text.trimmingCharacters(in: CharacterSet(charactersIn: "，。,.！!？? 　"))
        let tails = ["一下吧", "一下", "吧", "啊", "呀", "呢", "嘛", "啦", "哦"]
        var stripped = true
        while stripped {
            stripped = false
            for tail in tails where core.hasSuffix(tail) && core.count > tail.count {
                core = String(core.dropLast(tail.count))
                stripped = true
                break
            }
        }
        let lowered = core.lowercased()
        for entry in table where entry.names.contains(where: { $0.lowercased() == lowered }) {
            if let url = URL(string: entry.url) {
                return .openApp(name: entry.display, url: url)
            }
        }
        return nil
    }
}
