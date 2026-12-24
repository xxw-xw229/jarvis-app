import XCTest

/// 操控动作层：读元素树 / 截图 / 打开软件 / 点按 / 滑动 / 打字 / 主页。
/// 每条指令干完都回 JSON；找不到元素报错停下，不盲点。
/// 坐标一律归一化（0~1，左上原点），和屏幕尺寸无关。
final class RunnerActions {
    /// 最近一次打开/指定的软件，tree/tap/type 没带 bundleId 时用它。
    private var currentBundleId = "com.apple.springboard"

    func perform(method: String, path: String, body: [String: Any]) -> (Int, [String: Any]) {
        switch (method, path) {
        case ("GET", "/status"):
            return (200, ["ok": true, "runner": "JarvisRunner", "version": "0.8",
                          "currentBundleId": currentBundleId])
        case ("POST", "/launch"):
            return launch(body)
        case ("POST", "/tree"):
            return tree(body)
        case ("POST", "/screenshot"):
            return screenshot()
        case ("POST", "/tap"):
            return tap(body)
        case ("POST", "/tapLabel"):
            return tapLabel(body)
        case ("POST", "/swipe"):
            return swipe(body)
        case ("POST", "/type"):
            return type(body)
        case ("POST", "/home"):
            XCUIDevice.shared.press(.home)
            return (200, ["ok": true])
        default:
            return (404, ["ok": false, "error": "不认识的指令 \(method) \(path)"])
        }
    }

    private func app(for body: [String: Any]) -> XCUIApplication {
        if let bid = body["bundleId"] as? String, !bid.isEmpty {
            currentBundleId = bid
        }
        return XCUIApplication(bundleIdentifier: currentBundleId)
    }

    private func launch(_ body: [String: Any]) -> (Int, [String: Any]) {
        guard let bid = body["bundleId"] as? String, !bid.isEmpty else {
            return (400, ["ok": false, "error": "缺 bundleId"])
        }
        currentBundleId = bid
        let app = XCUIApplication(bundleIdentifier: bid)
        app.activate()
        let ok = app.wait(for: .runningForeground, timeout: 8)
        return (ok ? 200 : 500,
                ["ok": ok, "bundleId": bid,
                 "error": ok ? "" : "软件没到前台，可能没装或被系统拦了"])
    }

    /// 元素树：递归快照，限深 12、限 800 个节点，防超大界面撑爆。
    private func tree(_ body: [String: Any]) -> (Int, [String: Any]) {
        let app = app(for: body)
        do {
            let snap = try app.snapshot()
            var budget = 800
            let node = serialize(snap, depth: 0, budget: &budget)
            return (200, ["ok": true, "bundleId": currentBundleId,
                          "screenBounds": ["w": Double(app.frame.width),
                                           "h": Double(app.frame.height)],
                          "tree": node])
        } catch {
            return (500, ["ok": false,
                          "error": "读元素树失败：\(error.localizedDescription)"])
        }
    }

    private func serialize(_ snap: XCUIElementSnapshot,
                           depth: Int, budget: inout Int) -> [String: Any] {
        budget -= 1
        var node: [String: Any] = [
            "type": snap.elementType.rawValue,
            "identifier": snap.identifier,
            "label": snap.label,
            "frame": ["x": Double(snap.frame.origin.x), "y": Double(snap.frame.origin.y),
                      "w": Double(snap.frame.size.width), "h": Double(snap.frame.size.height)],
        ]
        // 密码框的值绝不回传
        if snap.elementType != .secureTextField, let value = snap.value {
            node["value"] = String(describing: value)
        }
        if depth < 12, budget > 0, !snap.children.isEmpty {
            var kids: [[String: Any]] = []
            for child in snap.children {
                if budget <= 0 { break }   // 800 节点硬上限
                kids.append(serialize(child, depth: depth + 1, budget: &budget))
            }
            node["children"] = kids
        }
        return node
    }

    private func screenshot() -> (Int, [String: Any]) {
        let png = XCUIScreen.main.screenshot().pngRepresentation
        return (200, ["ok": true, "pngBase64": png.base64EncodedString()])
    }

    private func tap(_ body: [String: Any]) -> (Int, [String: Any]) {
        guard let x = (body["x"] as? NSNumber)?.doubleValue,
              let y = (body["y"] as? NSNumber)?.doubleValue,
              (0...1).contains(x), (0...1).contains(y) else {
            return (400, ["ok": false, "error": "坐标要 0~1 归一化 x/y"])
        }
        let app = app(for: body)
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).tap()
        return (200, ["ok": true])
    }

    /// 按文字/标识找元素点：先 label 后 identifier，找不到就报错，不盲点相近的。
    private func tapLabel(_ body: [String: Any]) -> (Int, [String: Any]) {
        guard let text = body["label"] as? String, !text.isEmpty else {
            return (400, ["ok": false, "error": "缺 label"])
        }
        // 敏感动作闸下沉到组件：发送/删除/付款等没带已确认标记一律拒绝
        let sensitive = ["发送", "删除", "付款", "支付", "转账", "确认支付", "立即购买", "提交订单"]
        if sensitive.contains(where: { text.contains($0) }),
           body["confirmed"] as? Bool != true {
            return (403, ["ok": false,
                          "error": "「\(text)」是敏感动作，要先生先确认（confirmed=true）才点"])
        }
        let app = app(for: body)
        let byLabel = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", text))
        let byId = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@", text))
        let query = byLabel.count > 0 ? byLabel : byId
        guard query.firstMatch.waitForExistence(timeout: 3) else {
            return (404, ["ok": false, "error": "屏幕上没找到「\(text)」，停下不盲点"])
        }
        let index = (body["index"] as? NSNumber)?.intValue ?? 0
        if query.count > 1, body["index"] == nil {
            return (409, ["ok": false,
                          "error": "「\(text)」有 \(query.count) 个，分不清点哪个，停下不盲点"])
        }
        guard index >= 0, index < query.count else {
            return (400, ["ok": false, "error": "index 超出范围"])
        }
        let target = query.element(boundBy: index)
        guard target.isHittable else {
            return (409, ["ok": false,
                          "error": "「\(text)」被挡住点不到，停下不盲点遮挡物"])
        }
        target.tap()
        return (200, ["ok": true, "label": text])
    }

    private func swipe(_ body: [String: Any]) -> (Int, [String: Any]) {
        func num(_ k: String) -> Double? { (body[k] as? NSNumber)?.doubleValue }
        guard let fx = num("fromX"), let fy = num("fromY"),
              let tx = num("toX"), let ty = num("toY") else {
            return (400, ["ok": false, "error": "缺 fromX/fromY/toX/toY（0~1）"])
        }
        guard [fx, fy, tx, ty].allSatisfy({ (0...1).contains($0) }) else {
            return (400, ["ok": false, "error": "坐标要 0~1 归一化"])
        }
        let app = app(for: body)
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: fx, dy: fy))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: tx, dy: ty))
        from.press(forDuration: 0.05, thenDragTo: to)
        return (200, ["ok": true])
    }

    private func type(_ body: [String: Any]) -> (Int, [String: Any]) {
        guard let text = body["text"] as? String, !text.isEmpty else {
            return (400, ["ok": false, "error": "缺 text"])
        }
        let app = app(for: body)
        guard app.keyboards.firstMatch.waitForExistence(timeout: 3) else {
            return (409, ["ok": false,
                          "error": "键盘没弹出来，先点中输入框再打字"])
        }
        // 只对带焦点的输入框打字，没焦点就报错，不硬打把组件打挂
        let focused = app.descendants(matching: .any)
            .matching(NSPredicate(format: "hasKeyboardFocus == true")).firstMatch
        guard focused.exists else {
            return (409, ["ok": false, "error": "没有输入框获得焦点，先点中输入框"])
        }
        focused.typeText(text)
        return (200, ["ok": true])
    }
}
