import Foundation

/// 操控组件（JarvisRunner）客户端：只和本机 127.0.0.1 的常驻测试通道说话。
///
/// 现状如实说：0.8 只接了探活（ping），证明通道在不在。
/// 看屏幕/点按/打字的指令接口在 Runner 侧已备好（见 JarvisRunnerUITests），
/// 但配对、回环、签名名额没在真机走完之前，贾维斯不发操控指令，
/// 也不假装能控制屏幕。发送/删除/付款永远先确认，付款/Face ID/验证码本人来。
enum RunnerClient {
    static let baseURL = URL(string: "http://127.0.0.1:8100")!

    /// 探活：GET /status，2 秒超时。连不上就如实返回 false。
    static func ping() async -> Bool {
        var req = URLRequest(url: baseURL.appendingPathComponent("status"))
        req.timeoutInterval = 2
        req.setValue("Jarvis", forHTTPHeaderField: "X-Jarvis-Client")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["ok"] as? Bool == true,
                  obj["runner"] as? String == "JarvisRunner" else { return false }
            return true
        } catch {
            return false
        }
    }
}
