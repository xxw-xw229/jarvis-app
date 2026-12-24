import Foundation
import Combine
import Security
import UserNotifications
import Network
import UIKit

/// 配对拉起状态机（1.2：Bonjour 发布修复，未真机验证）。
/// 流程见 docs/PAIRING-PLAN.md：广播配对 → 回环 → 隧道 → DDI → 拉起 → 探活。
/// 规矩：失败把 Rust 核心回传的原始报错原样显示在设置页并分类，
/// 不假装已连接；配对文件只存本机 Application Support（Complete 保护、
/// 排除备份），令牌只存钥匙串，两者永不进日志/聊天/仓库。

/// Rust 核心事件回调（C 函数指针，不能捕获上下文，靠 ctx 传回控制器）。
/// 事件 JSON 形如 {"event":"advertise|pin|paired|progress|error",...}，
/// 协议定义见 core/include/jarvis_core.h。
private func jarvisCoreEventCallback(_ json: UnsafePointer<CChar>?,
                                     _ ctx: UnsafeMutableRawPointer?) {
    guard let json, let ctx else { return }
    let text = String(cString: json)
    let controller = Unmanaged<PairingController>.fromOpaque(ctx).takeUnretainedValue()
    Task { @MainActor in controller.handleCoreEvent(text) }
}

@MainActor
final class PairingController: NSObject, ObservableObject {
    enum Stage: Equatable {
        case unpaired            // 还没配对
        case advertising         // 已广播，等用户去设置里点「与贾维斯配对」
        case waitingPIN(String)  // 配对码已生成（通知已推）
        case paired              // 配对文件已落盘
        case connecting          // 回环/隧道/DDI/拉起中（detail 显示当前步）
        case connected           // 8100/status 通
        case failed(stage: String, raw: String)
    }

    @Published private(set) var stage: Stage
    @Published private(set) var detail: String = ""
    /// 原始日志：核心事件、每步返回码、系统报错原样留档，设置页可选中复制。
    /// 只记阶段与报错，不记配对文件内容、不记令牌。
    @Published private(set) var rawLog: [String] = []
    @Published private(set) var busy = false

    /// 配对文件：Application Support/Pairing/rp_pairing_file.plist。
    static var pairingPath: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        return base.appendingPathComponent("Pairing/rp_pairing_file.plist")
    }
    var isPaired: Bool { FileManager.default.fileExists(atPath: Self.pairingPath.path) }

    var stageText: String {
        switch stage {
        case .unpaired: return "未配对"
        case .advertising: return "广播中，等您去设置里配对"
        case .waitingPIN: return "等您输入配对码"
        case .paired: return "已配对，未连接"
        case .connecting: return "连接中"
        case .connected: return "已连接，操控组件在线"
        case .failed(let s, _): return "失败（\(Self.stageName(s))）"
        }
    }
    var pinText: String? {
        if case .waitingPIN(let pin) = stage { return pin }
        return nil
    }
    static func stageName(_ s: String) -> String {
        switch s {
        case "pairing": return "配对"
        case "loopback": return "回环隧道"
        case "ddi": return "开发者镜像"
        case "launch": return "拉起组件"
        case "token": return "令牌"
        default: return s
        }
    }

    private var netService: NetService?
    private var publishAttempt = 0
    private var lastAdvertise: (name: String, port: Int32, txt: [String: Data])?
    private var probeListener: NWListener?
    private var probeBrowser: NWBrowser?
    private var bgTask: UIBackgroundTaskIdentifier = .invalid

    override init() {
        stage = FileManager.default.fileExists(atPath: Self.pairingPath.path)
            ? .paired : .unpaired
        super.init()
    }

    private func log(_ line: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        rawLog.append("[\(fmt.string(from: Date()))] \(line)")
        if rawLog.count > 200 { rawLog.removeFirst(rawLog.count - 200) }
    }
    func clearLog() { rawLog = [] }

    // MARK: - 第一步：本机配对（iOS 27 host mode）

    func startPairing() {
        guard !busy else { return }
        busy = true
        stage = .advertising
        detail = "正在广播。去手机「设置 → 隐私与安全性 → 开发者模式」，点「与贾维斯配对」；配对码会用通知推给您。"
        log("pairing: 开始广播配对 host")
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound]) { [weak self] granted, error in
                Task { @MainActor in
                    if let error {
                        self?.log("pairing: 通知权限请求报错 \(error.localizedDescription)")
                    } else if !granted {
                        self?.log("pairing: 通知未授权，配对码只能回贾维斯设置页看")
                    }
                }
            }
        do {
            try FileManager.default.createDirectory(
                at: Self.pairingPath.deletingLastPathComponent(),
                withIntermediateDirectories: true)
        } catch {
            fail(stage: "pairing", raw: "建配对目录失败：\(error.localizedDescription)")
            busy = false
            return
        }
        publishAttempt = 0
        beginBackgroundKeepAlive()
        // 先用探针服务把「本地网络」授权弹窗在前台逼出来并等它落定，
        // 再启动核心广播。1.1 直接发 pairable-host：弹窗/授权未落定时
        // mDNSResponder 先报已发布、约 11 秒后 didNotPublish -72000/10，
        // 用户事后在设置里打开本地网络也救不回那次发布。
        Task { @MainActor in
            await self.requestLocalNetworkAuthorization()
            self.launchPairHostCore()
        }
    }

    private func launchPairHostCore() {
        let path = Self.pairingPath.path
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        // jarvis_pair_host 阻塞到配对完成/失败，必须放后台队列；
        // 闭包强引用 self，保证回调 ctx 在调用期间有效。
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let rc = path.withCString { jarvis_pair_host($0, jarvisCoreEventCallback, ctx) }
            Task { @MainActor in
                self.busy = false
                self.log("pairing: jarvis_pair_host 返回 \(rc)")
                if rc == 0 {
                    self.protectPairingFile()
                    self.stage = .paired
                    self.detail = "配对好了。开 Wi-Fi 和 WireGuard 的 Loopback，点「连接操控组件」。"
                } else if case .failed = self.stage {
                    // 核心已通过 error 事件给出原始报错，不覆盖
                } else {
                    self.fail(stage: "pairing", raw: "jarvis_pair_host 返回 \(rc)，核心没给详情")
                }
                self.netService?.stop()
                self.netService = nil
                self.endBackgroundKeepAlive()
            }
        }
    }

    /// 配对时用户要切到系统设置，申请后台时间保住广播与监听不被挂起。
    private func beginBackgroundKeepAlive() {
        endBackgroundKeepAlive()
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "jarvis-pairing") { [weak self] in
            Task { @MainActor in self?.endBackgroundKeepAlive() }
        }
    }
    private func endBackgroundKeepAlive() {
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
    }

    /// 本地网络授权探针：NWListener+NWBrowser 用自有探针类型
    /// _jarvisprobe._tcp（已声明进 NSBonjourServices）触发系统弹窗。
    /// 等 listener ready / browser 有结果或 8 秒超时，状态原样进日志；
    /// 无论结果如何都继续配对（广播失败还有自动重试兜底）。
    private func requestLocalNetworkAuthorization() async {
        log("pairing: 先触发本地网络授权探针 _jarvisprobe._tcp")
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            var resumed = false
            let resumeOnce = { if !resumed { resumed = true; cont.resume() } }
            do {
                let params = NWParameters.tcp
                params.includePeerToPeer = true
                let listener = try NWListener(using: params)
                listener.service = NWListener.Service(name: "JarvisProbe", type: "_jarvisprobe._tcp")
                listener.newConnectionHandler = { $0.cancel() }
                listener.stateUpdateHandler = { [weak self] state in
                    Task { @MainActor in
                        self?.log("pairing: 探针 listener 状态 \(state)")
                        if case .ready = state {
                            // 给授权弹窗留出落定时间再广播正式服务
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            resumeOnce()
                        }
                        if case .failed(let e) = state {
                            self?.log("pairing: 探针 listener 失败 \(e)（本地网络多半未授权）")
                            resumeOnce()
                        }
                    }
                }
                probeListener = listener
                listener.start(queue: .main)
                let browser = NWBrowser(for: .bonjour(type: "_jarvisprobe._tcp", domain: nil),
                                        using: params)
                browser.stateUpdateHandler = { [weak self] state in
                    Task { @MainActor in
                        self?.log("pairing: 探针 browser 状态 \(state)")
                        if case .failed(let e) = state {
                            self?.log("pairing: 探针 browser 失败 \(e)")
                        }
                    }
                }
                probeBrowser = browser
                browser.start(queue: .main)
            } catch {
                log("pairing: 探针启动报错 \(error.localizedDescription)")
                resumeOnce()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                Task { @MainActor in resumeOnce() }
            }
        }
        probeBrowser?.cancel(); probeBrowser = nil
        probeListener?.cancel(); probeListener = nil
        log("pairing: 授权探针结束，开始正式广播")
    }

    /// 配对文件落盘后加固：Complete 文件保护 + 排除备份。
    private func protectPairingFile() {
        let url = Self.pairingPath
        do {
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutable = url
            try mutable.setResourceValues(values)
        } catch {
            log("pairing: 配对文件加固报错 \(error.localizedDescription)")
        }
    }

    func deletePairing() {
        stop()
        do {
            if isPaired { try FileManager.default.removeItem(at: Self.pairingPath) }
            stage = .unpaired
            detail = "配对已删除，要重新点「开始配对」。"
            log("pairing: 配对文件已删除")
        } catch {
            fail(stage: "pairing", raw: "删配对文件失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 第二步起：一键连接（回环 → 隧道 → DDI → 拉起 → 探活）

    func connect() {
        guard !busy else { return }
        guard isPaired else {
            stage = .unpaired
            detail = "还没配对，先点「开始配对」。"
            return
        }
        guard Self.loopbackInterfaceUp() else {
            fail(stage: "loopback",
                 raw: "没检测到 10.7.x 回环隧道：开 Wi-Fi 和 WireGuard 里的 Loopback，关掉 a-Shell 再试")
            return
        }
        busy = true
        stage = .connecting
        Task { @MainActor in
            defer { busy = false }
            let ctx = self.ctx
            let steps: [(String, String, () -> Int32)] = [
                ("loopback", "启动回环应答端", { jarvis_loopback_start(jarvisCoreEventCallback, ctx) }),
                ("loopback", "建开发者隧道", {
                    Self.pairingPath.path.withCString {
                        jarvis_tunnel_connect($0, jarvisCoreEventCallback, ctx)
                    }
                }),
            ]
            for (stageName, label, body) in steps {
                detail = "\(label)…"
                log("\(stageName): \(label)")
                let rc = await runCore(body)
                log("\(stageName): \(label) 返回 \(rc)")
                if rc != 0 {
                    if case .failed = stage {} else {
                        fail(stage: stageName, raw: "\(label)返回 \(rc)，核心没给详情")
                    }
                    return
                }
            }
            // DDI：Swift 侧下载+SHA-384 校验，核心侧 cryptexd 安装。
            detail = "准备开发者镜像（首次要下载约 100MB）…"
            let ddiDir: URL
            do {
                ddiDir = try await DDIStore.ensureDownloaded { [weak self] msg in
                    Task { @MainActor in self?.log("ddi: \(msg)") }
                }
            } catch {
                fail(stage: "ddi", raw: "DDI 下载/校验失败：\(error.localizedDescription)")
                return
            }
            detail = "安装开发者镜像…"
            let ddiRC = await runCore {
                ddiDir.path.withCString { jarvis_ensure_ddi($0, jarvisCoreEventCallback, ctx) }
            }
            log("ddi: jarvis_ensure_ddi 返回 \(ddiRC)")
            if ddiRC != 0 {
                if case .failed = stage {} else {
                    fail(stage: "ddi", raw: "jarvis_ensure_ddi 返回 \(ddiRC)，核心没给详情")
                }
                return
            }
            // 拉起 Runner：令牌存钥匙串，经环境变量注入（Runner 侧默认拒绝）。
            detail = "拉起操控组件…"
            let token = runnerToken()
            let launchRC = await runCore {
                token.withCString { jarvis_launch_runner($0, jarvisCoreEventCallback, ctx) }
            }
            log("launch: jarvis_launch_runner 返回 \(launchRC)")
            if launchRC != 0 {
                if case .failed = stage {} else {
                    fail(stage: "launch", raw: "jarvis_launch_runner 返回 \(launchRC)，核心没给详情")
                }
                return
            }
            detail = "等操控组件上线（最多 60 秒）…"
            if await waitForRunner() {
                detail = "连上了。之后说指令即可，发送/删除/付款先确认。"
            }
        }
    }

    private var ctx: UnsafeMutableRawPointer {
        Unmanaged.passUnretained(self).toOpaque()
    }

    /// 阻塞型核心调用放后台队列，await 其返回码。
    private func runCore(_ body: @escaping () -> Int32) async -> Int32 {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: body())
            }
        }
    }

    /// Runner 令牌：钥匙串里有就复用，没有就生成 32 字节随机 hex 存下。
    private func runnerToken() -> String {
        if let saved = KeychainStore.load(account: "runnerToken"), saved.count >= 32 {
            return saved
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = status == errSecSuccess
            ? bytes.map { String(format: "%02x", $0) }.joined()
            : (0..<4).map { _ in UUID().uuidString.replacingOccurrences(of: "-", with: "") }
                .joined().lowercased()
        KeychainStore.save(token, account: "runnerToken")
        log("token: 已生成新令牌并存钥匙串（值不进日志）")
        return token
    }

    /// getifaddrs 查 10.7.x 接口（WireGuard 回环在不在）。
    static func loopbackInterfaceUp() -> Bool {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return false }
        defer { freeifaddrs(addrs) }
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let c = cur {
            defer { cur = c.pointee.ifa_next }
            guard let sa = c.pointee.ifa_addr,
                  sa.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host,
                           socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0,
               String(cString: host).hasPrefix("10.7.") { return true }
        }
        return false
    }

    /// 拉起后探活：最多轮询 60 秒，通了才算已连接（复用 RunnerClient）。
    func waitForRunner() async -> Bool {
        for i in 0..<30 {
            if await RunnerClient.ping() {
                stage = .connected
                log("launch: 8100/status 已通（第 \(i + 1) 次探活）")
                return true
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        fail(stage: "launch", raw: "Runner 拉起后 60 秒内 8100/status 没通")
        return false
    }

    /// 急停：用户说停、锁屏、切走超时都走这里。
    func stop() {
        jarvis_session_stop()
        jarvis_loopback_stop()
        probeBrowser?.cancel(); probeBrowser = nil
        probeListener?.cancel(); probeListener = nil
        endBackgroundKeepAlive()
        netService?.stop()
        netService = nil
        if stage == .connected || stage == .connecting || stage == .advertising {
            stage = isPaired ? .paired : .unpaired
            detail = "已停止。"
        }
        log("session: 已停止会话与回环应答端")
    }

    private func fail(stage s: String, raw: String) {
        stage = .failed(stage: s, raw: raw)
        detail = raw
        log("\(s): 失败 \(raw)")
    }

    // MARK: - 核心事件

    func handleCoreEvent(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = obj["event"] as? String else {
            log("core: 无法解析的事件 \(text)")
            return
        }
        switch event {
        case "advertise":
            // 核心已绑定监听并生成主机身份，Swift 负责 Bonjour 广播
            // （App 只能发布 Info.plist NSBonjourServices 声明的类型）。
            let serviceId = obj["service_id"] as? String ?? "Jarvis"
            let port = (obj["port"] as? NSNumber)?.int32Value ?? 0
            var txt: [String: Data] = [:]
            if let rawTxt = obj["txt"] as? [String: Any] {
                for (k, v) in rawTxt {
                    if let s = v as? String { txt[k] = Data(s.utf8) }
                }
            }
            log("pairing: 广播 \(serviceId) 端口 \(port) TXT \(txt.keys.sorted().joined(separator: ","))")
            publishBonjour(name: serviceId, port: port, txt: txt)
        case "pin":
            if let pin = obj["pin"] as? String { postPINNotification(pin) }
        case "paired":
            log("pairing: 核心报告配对成功")
            stage = .paired
        case "progress":
            let s = obj["stage"] as? String ?? "core"
            let msg = obj["detail"] as? String ?? ""
            if !msg.isEmpty { detail = msg; log("\(s): \(msg)") }
        case "error":
            let s = obj["stage"] as? String ?? "core"
            let raw = obj["raw"] as? String ?? text
            fail(stage: s, raw: raw)
        default:
            log("core: 未知事件 \(text)")
        }
    }

    private func publishBonjour(name: String, port: Int32, txt: [String: Data]) {
        lastAdvertise = (name, port, txt)
        publishAttempt += 1
        netService?.stop()
        // 类型字符串与 Info.plist NSBonjourServices 声明逐字一致（不带尾点）。
        // 1.1 发布用 "_remotepairing-pairable-host._tcp."、声明无尾点，
        // 本地网络门控按声明放行，写法不一致会被 mDNSResponder 拒
        // （didNotPublish -72000 / domain 10）。重试时换空 domain 再试。
        let domain = publishAttempt >= 3 ? "" : "local."
        let service = NetService(domain: domain,
                                 type: "_remotepairing-pairable-host._tcp",
                                 name: name, port: port)
        service.delegate = self
        if !txt.isEmpty {
            let ok = service.setTXTRecord(NetService.data(fromTXTRecord: txt))
            log("pairing: TXT 写入 \(ok ? "成功" : "失败")（\(txt.count) 项）")
        }
        service.schedule(in: .main, forMode: .common)
        service.publish()
        netService = service
        log("pairing: 第 \(publishAttempt) 次发布 domain=\(domain.isEmpty ? "(默认)" : domain) type=_remotepairing-pairable-host._tcp")
    }

    private func postPINNotification(_ pin: String) {
        // 用户在设置里时贾维斯在后台，配对码靠本地通知送达；
        // 设置页也同步大字显示，通知没授权时回来看。
        stage = .waitingPIN(pin)
        detail = "配对码 \(pin)：在开发者模式配对页输入。"
        log("pairing: 配对码已生成（通知已推，码不在日志留档）")
        let content = UNMutableNotificationContent()
        content.title = "贾维斯配对码"
        content.body = "在开发者模式配对页输入：\(pin)"
        content.sound = .default
        let req = UNNotificationRequest(identifier: "jarvis-pair-pin",
                                        content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { [weak self] error in
            if let error {
                Task { @MainActor in
                    self?.log("pairing: 通知发送报错 \(error.localizedDescription)")
                }
            }
        }
    }
}

// MARK: - NetServiceDelegate（广播成败原样进日志）

extension PairingController: NetServiceDelegate {
    nonisolated func netServiceDidPublish(_ sender: NetService) {
        Task { @MainActor in self.log("pairing: Bonjour 广播已发布 \(sender.name)") }
    }
    nonisolated func netService(_ sender: NetService,
                                didNotPublish errorDict: [String: NSNumber]) {
        let raw = errorDict.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")
        Task { @MainActor in
            self.log("pairing: Bonjour 发布被拒 \(raw)")
            // -72000/10 多为本地网络授权未落定/写法被门控拒：核心还在等
            // 设备连入，不要一次失败就判死，隔几秒换写法自动重发。
            if self.busy, self.publishAttempt < 5, let adv = self.lastAdvertise {
                self.detail = "广播被系统拒了（\(raw)），正在自动重试…确认本地网络已打开、Wi-Fi 已连、VPN/Loopback 先关。"
                let delay = Double(self.publishAttempt) * 3.0
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.busy else { return }
                    self.publishBonjour(name: adv.name, port: adv.port, txt: adv.txt)
                }
            } else if self.busy {
                self.fail(stage: "pairing",
                          raw: "Bonjour 广播失败：\(raw)。已重试 \(self.publishAttempt) 次。请确认：本地网络已打开（打开后杀掉贾维斯重开）、Wi-Fi 已连、配对时先关 VPN/Loopback。")
            }
        }
    }
}
