import Foundation
import CoreLocation

/// 联网自己查：天气（Open-Meteo 免密钥）、搜索/新闻/比价（公开搜索结果摘要）。
/// 查不到就如实说，绝不编价格、编新闻。

enum NetError: LocalizedError {
    case badResponse
    case notFound(String)
    var errorDescription: String? {
        switch self {
        case .badResponse: return "接口没回话"
        case .notFound(let s): return s
        }
    }
}

private func getJSON(_ urlString: String) async throws -> [String: Any] {
    guard let url = URL(string: urlString) else { throw NetError.badResponse }
    var req = URLRequest(url: url)
    req.timeoutInterval = 12
    let (data, resp) = try await URLSession.shared.data(for: req)
    guard (resp as? HTTPURLResponse)?.statusCode == 200,
          let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw NetError.badResponse
    }
    return json
}

private func enc(_ s: String) -> String {
    s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
}

// MARK: - 天气：Open-Meteo，免密钥，自己查自己播报，不打开天气 App

enum WeatherService {
    /// city 为空时用定位坐标。返回管家式播报句。
    static func report(city: String) async throws -> String {
        var lat: Double, lon: Double, place: String
        if city.isEmpty {
            guard let loc = await LocationFetcher.current() else {
                throw NetError.notFound("先生，没拿到定位。您说个城市，我马上查，比如「北京天气」。")
            }
            lat = loc.coordinate.latitude
            lon = loc.coordinate.longitude
            place = await LocationFetcher.cityName(for: loc) ?? "您这儿"
        } else {
            let geo = try await getJSON("https://geocoding-api.open-meteo.com/v1/search?name=\(enc(city))&count=1&language=zh&format=json")
            guard let first = (geo["results"] as? [[String: Any]])?.first,
                  let la = first["latitude"] as? Double,
                  let lo = first["longitude"] as? Double else {
                throw NetError.notFound("先生，「\(city)」这个地方我没查到，换个城市名说给我。")
            }
            lat = la; lon = lo
            place = (first["name"] as? String) ?? city
        }
        let url = "https://api.open-meteo.com/v1/forecast?latitude=\(lat)&longitude=\(lon)"
            + "&current=temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m"
            + "&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max"
            + "&timezone=auto&forecast_days=2"
        let json = try await getJSON(url)
        guard let cur = json["current"] as? [String: Any],
              let temp = cur["temperature_2m"] as? Double else { throw NetError.badResponse }
        let feels = cur["apparent_temperature"] as? Double
        let humidity = cur["relative_humidity_2m"] as? Double
        let wind = cur["wind_speed_10m"] as? Double
        let code = (cur["weather_code"] as? NSNumber)?.intValue ?? -1

        var s = "先生，\(place)现在\(condition(code))，\(fmt(temp))度"
        if let feels, abs(feels - temp) >= 2 { s += "，体感\(fmt(feels))度" }
        if let daily = json["daily"] as? [String: Any],
           let maxs = daily["temperature_2m_max"] as? [Double],
           let mins = daily["temperature_2m_min"] as? [Double],
           let hi = maxs.first, let lo = mins.first {
            s += "。今天\(fmt(lo))到\(fmt(hi))度"
            if let pops = daily["precipitation_probability_max"] as? [Double],
               let pop = pops.first, pop >= 30 {
                s += "，下雨概率\(Int(pop))%，出门带伞"
            }
            if maxs.count > 1, mins.count > 1,
               let codes = daily["weather_code"] as? [NSNumber], codes.count > 1 {
                s += "。明天\(condition(codes[1].intValue))，\(fmt(mins[1]))到\(fmt(maxs[1]))度"
            }
        }
        if let humidity { s += "。湿度\(Int(humidity))%" }
        if let wind, wind >= 20 { s += "，风有点大" }
        s += "。"
        return s
    }

    private static func fmt(_ v: Double) -> String { String(Int(v.rounded())) }

    private static func condition(_ code: Int) -> String {
        switch code {
        case 0: return "晴"
        case 1: return "晴间多云"
        case 2: return "多云"
        case 3: return "阴"
        case 45, 48: return "有雾"
        case 51, 53, 55: return "毛毛雨"
        case 56, 57: return "冻毛毛雨"
        case 61: return "小雨"
        case 63: return "中雨"
        case 65: return "大雨"
        case 66, 67: return "冻雨"
        case 71: return "小雪"
        case 73: return "中雪"
        case 75: return "大雪"
        case 77: return "雪粒"
        case 80: return "阵雨"
        case 81: return "较强阵雨"
        case 82: return "暴雨阵雨"
        case 85, 86: return "阵雪"
        case 95: return "雷阵雨"
        case 96, 99: return "雷阵雨带冰雹"
        default: return "天气"
        }
    }
}

/// 一次性定位：只在查天气没说城市时用，拿不到就如实说，不猜位置。
@MainActor
final class LocationFetcher: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var continuation: CheckedContinuation<CLLocation?, Never>?
    private static var retained: LocationFetcher?

    static func current() async -> CLLocation? {
        let fetcher = LocationFetcher()
        retained = fetcher
        let loc = await fetcher.fetch()
        retained = nil
        return loc
    }

    private func fetch() async -> CLLocation? {
        await withCheckedContinuation { cont in
            continuation = cont
            manager.delegate = self
            manager.desiredAccuracy = kCLLocationAccuracyKilometer
            switch manager.authorizationStatus {
            case .notDetermined:
                manager.requestWhenInUseAuthorization()
            case .authorizedWhenInUse, .authorizedAlways:
                manager.requestLocation()
            default:
                finish(nil)
                return
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                self.finish(nil)
            }
        }
    }

    private func finish(_ loc: CLLocation?) {
        continuation?.resume(returning: loc)
        continuation = nil
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways: manager.requestLocation()
        case .denied, .restricted: finish(nil)
        default: break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        finish(locations.last)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        finish(nil)
    }

    static func cityName(for loc: CLLocation) async -> String? {
        let geocoder = CLGeocoder()
        let marks = try? await geocoder.reverseGeocodeLocation(loc, preferredLocale: Locale(identifier: "zh_CN"))
        return marks?.first?.locality ?? marks?.first?.administrativeArea
    }
}

// MARK: - 搜索 / 新闻 / 比价：公开搜索结果摘要，自己总结播报

struct SearchHit {
    let title: String
    let link: String
    let snippet: String
}

enum SearchService {
    /// 必应公开结果（RSS 形式）。查不到返回空数组，调用方如实说并兜底打开网页。
    static func search(_ query: String, limit: Int = 8) async -> [SearchHit] {
        let urlString = "https://www.bing.com/search?format=rss&cc=CN&setlang=zh-Hans&q=\(enc(query))"
        guard let url = URL(string: urlString) else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let xml = String(data: data, encoding: .utf8) else { return [] }
        return parseRSS(xml, limit: limit)
    }

    private static func parseRSS(_ xml: String, limit: Int) -> [SearchHit] {
        var hits: [SearchHit] = []
        let itemPattern = "<item><title>(.*?)</title><link>(.*?)</link><description>(.*?)</description>"
        guard let regex = try? NSRegularExpression(pattern: itemPattern, options: [.dotMatchesLineSeparators]) else { return [] }
        let ns = xml as NSString
        for m in regex.matches(in: xml, range: NSRange(location: 0, length: ns.length)) {
            guard m.numberOfRanges == 4 else { continue }
            let title = decode(ns.substring(with: m.range(at: 1)))
            let link = decode(ns.substring(with: m.range(at: 2)))
            let snippet = decode(ns.substring(with: m.range(at: 3)))
            if !title.isEmpty { hits.append(SearchHit(title: title, link: link, snippet: snippet)) }
            if hits.count >= limit { break }
        }
        return hits
    }

    private static func decode(_ s: String) -> String {
        var t = s
        for (a, b) in [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&nbsp;", " ")] {
            t = t.replacingOccurrences(of: a, with: b)
        }
        // 去掉残留标签
        if let regex = try? NSRegularExpression(pattern: "<[^>]+>") {
            t = regex.stringByReplacingMatches(in: t, range: NSRange(location: 0, length: (t as NSString).length), withTemplate: "")
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 新闻/搜索播报：取前几条标题+摘要拼成管家话，不编造。
    static func briefing(topic: String, hits: [SearchHit]) -> String {
        let top = Array(hits.prefix(3))
        var s = "先生，\(topic)我查到了："
        for (i, hit) in top.enumerated() {
            s += "\(i + 1)、\(hit.title)。"
            let snip = hit.snippet
            if !snip.isEmpty, snip.count <= 90, !hit.title.contains(snip) {
                s += "\(snip)"
                if !snip.hasSuffix("。") { s += "。" }
            }
        }
        return s
    }

    /// 比价：从公开摘要里抽真实出现的价格。抽不到返回 nil，绝不编。
    /// 返回 (播报句, 是否查到价)
    static func priceBriefing(keyword: String) async -> (String, Bool) {
        let hits = await search("\(keyword) 价格 京东 淘宝 拼多多", limit: 10)
        var found: [(site: String, price: Double, title: String)] = []
        let pricePattern = "[¥￥]\\s?([0-9]{1,6}(?:\\.[0-9]{1,2})?)|([0-9]{1,6}(?:\\.[0-9]{1,2})?)\\s?元"
        let regex = try? NSRegularExpression(pattern: pricePattern)
        for hit in hits {
            let text = hit.title + " " + hit.snippet
            let site: String
            if text.contains("京东") || hit.link.contains("jd.com") { site = "京东" }
            else if text.contains("淘宝") || text.contains("天猫") || hit.link.contains("taobao") || hit.link.contains("tmall") { site = "淘宝" }
            else if text.contains("拼多多") || hit.link.contains("pinduoduo") || hit.link.contains("yangkeduo") { site = "拼多多" }
            else { site = "网上" }
            guard let regex else { continue }
            let ns = text as NSString
            for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                for g in 1...2 where m.range(at: g).location != NSNotFound {
                    if let v = Double(ns.substring(with: m.range(at: g))), v >= 1, v <= 200_000 {
                        found.append((site, v, hit.title))
                    }
                }
            }
        }
        // 每家只留最低的那个公开价
        var best: [String: Double] = [:]
        for f in found { best[f.site] = min(best[f.site] ?? .infinity, f.price) }
        let named = ["京东", "淘宝", "拼多多"].filter { best[$0] != nil }
        if named.isEmpty {
            if let any = best["网上"] {
                return ("先生，「\(keyword)」公开页面里查到的参考价约\(fmtPrice(any))元，没分清是哪家。正在打开京东，您再核对三家。只比价，付款您本人确认。", true)
            }
            return ("先生，「\(keyword)」的可靠价格我没查到，不敢瞎报。正在打开京东搜索，淘宝、拼多多在下面可切换。只比价，付款您本人确认。", false)
        }
        let parts = named.map { "\($0)约\(fmtPrice(best[$0]!))元" }
        let cheapest = named.min { best[$0]! < best[$1]! }!
        var s = "先生，「\(keyword)」公开价：\(parts.joined(separator: "，"))。"
        if named.count > 1 {
            let others = named.filter { $0 != cheapest }.map { best[$0]! }
            let diff = (others.min() ?? best[cheapest]!) - best[cheapest]!
            s += diff >= 1 ? "目前\(cheapest)最便宜，低约\(fmtPrice(diff))元。" : "几家价格差不多。"
        }
        s += "价格以页面为准，正在打开京东核对。只比价，付款您本人确认。"
        return (s, true)
    }

    private static func fmtPrice(_ v: Double) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%.2f", v)
    }
}
