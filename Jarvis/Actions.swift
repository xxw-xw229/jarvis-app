import Foundation
import UIKit

/// 第一阶段能真做的动作：打开软件、打电话、发短信、跑快捷指令、比价搜索。
/// 全部走苹果公开的跳转方式，不碰别的软件内部。
enum JarvisAction {
    case openApp(name: String, url: URL)
    case call(number: String)
    case sms(number: String, body: String)
    case runShortcut(name: String, input: String)
    case priceCompare(keyword: String)
    case webSearch(keyword: String)
    case replyOnly(String)

    var confirmText: String {
        switch self {
        case .openApp(let name, _): return "打开\(name)"
        case .call(let n): return "打电话给 \(n)"
        case .sms(let n, let b): return "发短信给 \(n)：\(b)"
        case .runShortcut(let name, _): return "运行快捷指令「\(name)」"
        case .priceCompare(let k): return "比价搜「\(k)」"
        case .webSearch(let k): return "搜索「\(k)」"
        case .replyOnly(let t): return t
        }
    }

    /// 需要本人确认的动作（发送类）。付款永远不在这里自动执行。
    var needsConfirm: Bool {
        switch self {
        case .sms, .call: return true
        default: return false
        }
    }

    @MainActor
    func perform() {
        switch self {
        case .openApp(_, let url):
            UIApplication.shared.open(url)
        case .call(let n):
            if let url = URL(string: "tel://\(n.filter { $0.isNumber || $0 == "+" })") {
                UIApplication.shared.open(url)
            }
        case .sms(let n, let body):
            let q = body.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            if let url = URL(string: "sms:\(n.filter { $0.isNumber || $0 == "+" })&body=\(q)") {
                UIApplication.shared.open(url)
            }
        case .runShortcut(let name, let input):
            var c = URLComponents(string: "shortcuts://run-shortcut")!
            c.queryItems = [
                URLQueryItem(name: "name", value: name),
                URLQueryItem(name: "input", value: "text"),
                URLQueryItem(name: "text", value: input),
            ]
            if let url = c.url { UIApplication.shared.open(url) }
        case .priceCompare(let k):
            // 先开京东搜索页；淘宝/拼多多入口在界面里并排给，一键切换。
            if let url = PriceSites.jd.searchURL(k) { UIApplication.shared.open(url) }
        case .webSearch(let k):
            let q = k.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            if let url = URL(string: "https://www.baidu.com/s?wd=\(q)") {
                UIApplication.shared.open(url)
            }
        case .replyOnly:
            break
        }
    }
}

enum PriceSites: String, CaseIterable {
    case jd = "京东"
    case taobao = "淘宝"
    case pinduoduo = "拼多多"

    func searchURL(_ keyword: String) -> URL? {
        let q = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        switch self {
        case .jd: return URL(string: "https://search.jd.com/Search?keyword=\(q)")
        case .taobao: return URL(string: "https://s.taobao.com/search?q=\(q)")
        case .pinduoduo: return URL(string: "https://mobile.yangkeduo.com/search_result.html?search_key=\(q)")
        }
    }
}

/// 常用软件跳转表（公开 URL Scheme；装了才跳得过去，跳不过去界面会提示）。
enum KnownApps {
    static let table: [(names: [String], display: String, url: String)] = [
        (["微信"], "微信", "weixin://"),
        (["淘宝"], "淘宝", "taobao://"),
        (["京东"], "京东", "openapp.jdmobile://"),
        (["拼多多"], "拼多多", "pinduoduo://"),
        (["抖音"], "抖音", "snssdk1128://"),
        (["小红书"], "小红书", "xhsdiscover://"),
        (["支付宝"], "支付宝", "alipay://"),
        (["地图", "高德"], "高德地图", "iosamap://"),
        (["相机"], "相机", "camera://"),
        (["设置"], "设置", UIApplication.openSettingsURLString),
    ]

    static func match(_ text: String) -> JarvisAction? {
        for entry in table where entry.names.contains(where: { text.contains($0) }) {
            if let url = URL(string: entry.url) {
                return .openApp(name: entry.display, url: url)
            }
        }
        return nil
    }
}
