import XCTest
import Network

/// JarvisRunner：我们自己写的操控组件（XCUITest 常驻测试通道）。
///
/// 原理：普通 App 被苹果沙盒挡住，看不到也碰不到别的软件；
/// 开发者测试通道里的 UI 测试程序可以读前台软件的元素树、截图、
/// 注入点按/滑动/打字。贾维斯主软件通过本机回环（127.0.0.1:8100）
/// 给它下指令，它干完回读结果。不是越狱，不注入别的软件进程。
///
/// 安全规矩（写死在组件里）：
/// - 只听 127.0.0.1，绝不开局域网/公网口；
/// - 操控指令默认拒绝：配对拉起时注入 JARVIS_RUNNER_TOKEN，
///   指令带对 x-jarvis-token 才执行，没配令牌只能探活；
/// - 组件只执行明确指令，不自己决定点什么；发送/删除/付款的确认
///   在贾维斯主软件那边先做完，付款/Face ID/验证码永远本人来；
/// - 找不到元素就报错停下，不盲点。
///
/// 现状：最小版代码，未真机验证。签名（.xctest 嵌套签）、本机配对、
/// 回环、拉起方式都要在小谢手机上逐个验，验过之前不说能控。
final class JarvisRunnerTests: XCTestCase {

    func testJarvisRunnerServer() throws {
        continueAfterFailure = true
        executionTimeAllowance = 24 * 3600   // 常驻不被默认测试超时杀掉
        let server = RunnerServer()
        try server.start(port: 8100)
        NSLog("[JarvisRunner] listening on 127.0.0.1:8100")
        // 常驻：泵主 RunLoop 等指令，直到系统把测试进程停掉。
        while true {
            RunLoop.current.run(until: Date().addingTimeInterval(3600))
        }
    }
}

/// 极简 HTTP 服务：只认本机回环，一条连接一个请求，JSON 进出。
final class RunnerServer {
    private var listener: NWListener?
    private let actions = RunnerActions()
    private let queue = DispatchQueue(label: "jarvis.runner.server")

    func start(port: UInt16) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw RunnerError.message("端口无效")
        }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host("127.0.0.1"),
                                                 port: nwPort)
        params.allowLocalEndpointReuse = true
        params.acceptLocalOnly = true   // 只收本机连接，不开局域网口
        let listener = try NWListener(using: params)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        // 等真绑定成功再报 listening；绑不上就抛错，不静默常驻装在线
        let ready = DispatchSemaphore(value: 0)
        var bindError: Error?
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case .failed(let err): bindError = err; ready.signal()
            default: break
            }
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 3) == .success, bindError == nil,
              listener.port == nwPort else {
            listener.cancel()
            throw RunnerError.message("监听 127.0.0.1:\(port) 失败：\(bindError?.localizedDescription ?? "超时/端口不对")")
        }
    }

    private func handle(_ conn: NWConnection) {
        // 对端不是回环直接断，双保险证明只听本机
        if let remote = conn.currentPath?.remoteEndpoint,
           case .hostPort(let host, _) = remote {
            let h = "\(host)"
            guard h.contains("127.0.0.1") || h.contains("::1") else {
                conn.cancel(); return
            }
        }
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let request = HTTPRequest.parse(buf) {
                self.dispatch(request, conn: conn)
                return
            }
            if isComplete || error != nil || buf.count > 1_048_576 {
                self.respond(conn, status: 400,
                             json: ["ok": false, "error": "请求不完整或过大"])
                return
            }
            self.receive(conn, buffer: buf)
        }
    }

    private func dispatch(_ req: HTTPRequest, conn: NWConnection) {
        // 自定义头闸：挡住网页里的简单 POST 冒充指令
        guard req.headers["x-jarvis-client"] == "Jarvis" else {
            respond(conn, status: 403, json: ["ok": false, "error": "缺贾维斯标识头"])
            return
        }
        if req.path == "/status" {
            // 探活不排动作队列，干活时也不会误报未连接
            respond(conn, status: 200,
                    json: ["ok": true, "runner": "JarvisRunner", "version": "0.8"])
            return
        }
        // 令牌闸默认拒绝：没配令牌就不执行任何操控指令（只探活），
        // 配对拉起时由主软件生成令牌存钥匙串、经环境注入，指令带 x-jarvis-token。
        guard let token = ProcessInfo.processInfo.environment["JARVIS_RUNNER_TOKEN"],
              !token.isEmpty else {
            respond(conn, status: 403,
                    json: ["ok": false, "error": "操控令牌未配置，拒绝执行（配对走完才开）"])
            return
        }
        guard req.headers["x-jarvis-token"] == token else {
            respond(conn, status: 401, json: ["ok": false, "error": "令牌不对"])
            return
        }
        // XCTest 动作必须在主线程做；服务在后台队列收，动作切回主 RunLoop
        DispatchQueue.main.async { [weak self] in
            guard let self else { conn.cancel(); return }
            let (status, json) = self.actions.perform(method: req.method,
                                                      path: req.path,
                                                      body: req.jsonBody)
            self.respond(conn, status: status, json: json)
        }
    }

    private func respond(_ conn: NWConnection, status: Int, json: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\n"
            + "Content-Type: application/json\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }
}

struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let jsonBody: [String: Any]

    /// 头和 body 都到齐才返回；没到齐返回 nil 继续收。
    static func parse(_ data: Data) -> HTTPRequest? {
        let sep = Data("\r\n\r\n".utf8)
        guard let headRange = data.range(of: sep) else { return nil }
        let headData = data.subdata(in: 0..<headRange.lowerBound)
        guard let head = String(data: headData, encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        let bodyStart = headRange.upperBound
        if headers["transfer-encoding"]?.contains("chunked") == true { return nil }
        let length = max(0, Int(headers["content-length"] ?? "0") ?? 0)
        guard data.count - bodyStart >= length else { return nil }
        let bodyData = length > 0 ? data.subdata(in: bodyStart..<(bodyStart + length)) : Data()
        let json = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any] ?? [:]
        let rawPath = String(parts[1])
        let path = rawPath.split(separator: "?").first.map(String.init) ?? rawPath
        return HTTPRequest(method: String(parts[0]), path: path,
                           headers: headers, jsonBody: json)
    }
}

enum RunnerError: Error {
    case message(String)
}
