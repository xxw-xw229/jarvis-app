import Foundation
import UIKit
import EventKit

/// 能真做的动作：打开软件、打电话、发短信、快捷指令、比价、导航、提醒、翻译等。
/// 全部走苹果公开方式，不碰别的软件内部。付款永远本人确认。
enum JarvisAction {
    case openApp(name: String, url: URL)
    case call(number: String)
    case sms(number: String, body: String)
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
    case reminder(title: String)
    case note(text: String)
    case translate(text: String)
    case replyOnly(String)

    var confirmText: String {
        switch self {
        case .openApp(let name, _): return "好的，先生。正在为您打开\(name)。"
        case .call(let n): return "先生，准备拨打 \(n)，请您确认。"
        case .sms(let n, let b): return "先生，短信已备好，发给 \(n)：\(b)。请您确认发送。"
        case .runShortcut(let name, _): return "好的，先生。正在运行快捷指令「\(name)」。"
        case .priceCompare(let k): return "好的，先生。正在为您查「\(k)」的价格，查完自动打开京东，淘宝、拼多多在下面可切换。只比价，下单付款由您本人确认。"
        case .priceAsk: return "先生，比什么？把商品名说给我，比如耳机。"
        case .priceFollowUp(let k):
            return k.isEmpty
                ? "先生，还没开始比。您说比什么，我马上查。"
                : "先生，正在为您比「\(k)」，京东已打开，淘宝、拼多多在下面点哪家看哪家。"
        case .webSearch(let k): return "好的，先生。正在为您查「\(k)」。"
        case .navigate(let p): return "好的，先生。正在为您导航去\(p)。"
        case .weather(let c): return c.isEmpty ? "好的，先生。正在为您查天气。" : "好的，先生。正在为您查\(c)的天气。"
        case .news(let t): return "好的，先生。正在为您查\(t)。"
        case .statusReport: return "先生，正在汇总状态…"
        case .remember(let t): return "记下了，先生：\(t)。以后我会照这个来。"
        case .recallMemory: return "先生，我记着的都在下面。"
        case .reminder(let t): return "好的，先生。已为您记下提醒：\(t)。"
        case .note(let t): return t.isEmpty ? "好的，先生。正在打开备忘录。" : "好的，先生。备忘内容「\(t)」已复制，正在打开备忘录，粘贴即可保存。"
        case .translate(let t): return "好的，先生。正在为您翻译「\(t)」。"
        case .replyOnly(let t): return t
        }
    }

    var needsConfirm: Bool {
        switch self {
        case .sms, .call: return true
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
        case .runShortcut(let name, let input):
            var c = URLComponents(string: "shortcuts://run-shortcut")!
            c.queryItems = [URLQueryItem(name: "name", value: name),
                            URLQueryItem(name: "input", value: "text"),
                            URLQueryItem(name: "text", value: input)]
            open(c.url, fail: "先生，快捷指令「\(name)」没跑起来，看看名字对不对。")
        case .priceCompare(let k):
            // 自动打开京东搜索，不用先生再点按钮；三家按钮保留切换
            PriceSites.jd.openSearch(k)
        case .priceAsk, .priceFollowUp:
            break
        case .webSearch(let k):
            let q = k.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            open(URL(string: "https://www.baidu.com/s?wd=\(q)"), fail: "先生，搜索没打开。")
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
        case .reminder(let title):
            ReminderMaker.create(title: title) { ok in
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
    /// 未完成待办（标题, 到期时间），状态汇报和主动提醒用。没授权返回空。
    static func upcoming() async -> [(String, Date?)] {
        let store = EKEventStore()
        let granted = await withCheckedContinuation { cont in
            store.requestFullAccessToReminders { ok, _ in cont.resume(returning: ok) }
        }
        guard granted else { return [] }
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

    static func create(title: String, done: @escaping @MainActor (Bool) -> Void) {
        let store = EKEventStore()
        store.requestFullAccessToReminders { granted, _ in
            Task { @MainActor in
                guard granted, let cal = store.defaultCalendarForNewReminders() else { done(false); return }
                let r = EKReminder(eventStore: store)
                r.title = title
                r.calendar = cal
                do { try store.save(r, commit: true); done(true) } catch { done(false) }
            }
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

    static func match(_ text: String) -> JarvisAction? {
        let sorted = table.sorted { ($0.names.map(\.count).max() ?? 0) > ($1.names.map(\.count).max() ?? 0) }
        for entry in sorted where entry.names.contains(where: { text.contains($0) }) {
            if let url = URL(string: entry.url) {
                return .openApp(name: entry.display, url: url)
            }
        }
        return nil
    }
}
