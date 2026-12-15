import Foundation

enum BrowserController: Equatable { case ai, user }

/// One conversation's tab in the shared, isolated Chrome.
@MainActor
final class BrowserPage {
    let key: UUID
    let targetID: String
    let sessionID: String
    var url = ""
    var title = ""
    var controller: BrowserController = .ai
    /// Set while the model asked the user to take over (login, payment, captcha…).
    var handoffReason: String?
    /// The user touched the page since the model last acted.
    var userActed = false
    var lastSnapshot: BrowserSnapshot?
    var frame: Data?
    var frameWidth: Double = 1280
    var frameHeight: Double = 860
    var frameCount = 0
    var screencasting = false
    /// CSS viewport forced by the floating window (nil = the default 1280x860).
    var viewport: CGSize?
    var dialogNote: String?
    var canGoBack = false
    var canGoForward = false

    init(key: UUID, targetID: String, sessionID: String) {
        self.key = key
        self.targetID = targetID
        self.sessionID = sessionID
    }
}

/// Owns the isolated Chrome (headless, own profile, CDP) and one page per conversation.
/// Never touches the user's real mouse/keyboard: all input goes through CDP.
@MainActor
final class BrowserManager {
    static let sharedKey = UUID(uuidString: "00000000-0000-0000-0000-00000000B0B0")!

    let supportDir: URL
    var profileDir: URL { supportDir.appendingPathComponent("browser/profile-default", isDirectory: true) }
    var headless = true
    var pages: [UUID: BrowserPage] = [:]
    private var connection: CDPConnection?
    private var process: Process?
    private var launching: Task<CDPConnection, Error>?
    private var userAgent: String?
    private var uaMetadata: [String: Any]?
    /// The conversation whose page is shown in the panel (only that page is screencast).
    var visibleKey: UUID? { didSet { if oldValue != visibleKey { updateScreencasts() } } }
    var downloadStatus: String?
    var lastError: String?

    var onChange: (() -> Void)?
    var onFrame: ((UUID) -> Void)?
    /// The model used a browser tool for this conversation (the UI opens the panel).
    var onActivate: ((UUID) -> Void)?
    /// The model closed this conversation's tab (browser_close).
    var onPageClosed: ((UUID) -> Void)?

    private var terminationObserver: NSObjectProtocol?

    init(supportDir: URL) {
        self.supportDir = supportDir
        // However the app exits (Cmd-Q, Sparkle relaunch, last window closed), let Chrome flush its cookies first.
        terminationObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("NSApplicationWillTerminateNotification"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutdown() }
        }
    }

    deinit { if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) } }

    var executable: String? { BrowserLauncher.findExecutable(supportDir: supportDir) }
    func page(_ key: UUID) -> BrowserPage? { pages[key] }

    // MARK: Lifecycle

    private func ensureConnection() async throws -> CDPConnection {
        if let connection, !connection.isClosed { return connection }
        if let launching { return try await launching.value }
        guard let exe = executable else {
            throw CDPError("未找到 Chrome / Chromium / Edge。请在右栏「浏览器」面板点「下载 Chrome for Testing」后重试。")
        }
        let task = Task<CDPConnection, Error> { @MainActor in
            let (process, endpoint) = try await BrowserLauncher.launch(executable: exe, userDataDir: self.profileDir, headless: self.headless)
            if let process { self.process = process }
            let conn = CDPConnection(url: endpoint)
            conn.onEvent = { [weak self] method, params, sessionID in
                Task { @MainActor in self?.handleEvent(method, params, sessionID) }
            }
            conn.onClose = { [weak self] in
                Task { @MainActor in self?.connectionClosed() }
            }
            let version = try await conn.send("Browser.getVersion", timeout: 10)
            if let ua = version["userAgent"] as? String {
                self.userAgent = ua.replacingOccurrences(of: "HeadlessChrome", with: "Chrome")
                self.uaMetadata = BrowserFingerprint.metadata(product: version["product"] as? String ?? "")
            }
            try await conn.send("Target.setDiscoverTargets", ["discover": true], timeout: 10)
            // --restore-last-session (needed for session cookies) also reopens last run's tabs: close those leftovers.
            if process != nil, let targets = (try? await conn.send("Target.getTargets", timeout: 10))?["targetInfos"] as? [[String: Any]] {
                for t in targets where (t["type"] as? String) == "page" {
                    if let id = t["targetId"] as? String { _ = try? await conn.send("Target.closeTarget", ["targetId": id], timeout: 5) }
                }
            }
            return conn
        }
        launching = task
        defer { launching = nil }
        let conn = try await task.value
        connection = conn
        return conn
    }

    private func connectionClosed() {
        connection = nil
        pages.removeAll()
        onChange?()
    }

    /// Closes Chrome cleanly (Browser.close) so it flushes cookies / local storage to the profile, then waits for it to exit.
    /// Killing it with SIGTERM loses the cookie store, which is what made every site ask for a fresh login.
    func shutdown() {
        let proc = process
        let conn = connection
        connection = nil
        pages.removeAll()
        process = nil
        guard let conn, !conn.isClosed else {
            if let proc, proc.isRunning { proc.terminate() }
            return
        }
        conn.sendAndWait("Browser.close")
        if let proc {
            let deadline = Date().addingTimeInterval(8)
            while proc.isRunning && Date() < deadline { usleep(100_000) }
            conn.close()
            if proc.isRunning { proc.terminate() }
        } else {
            usleep(1_500_000)   // a Chrome we attached to, not ours to wait on
            conn.close()
        }
    }

    @discardableResult
    func ensurePage(_ key: UUID) async throws -> BrowserPage {
        if let page = pages[key], let connection, !connection.isClosed { return page }
        let conn = try await ensureConnection()
        if let page = pages[key] { return page }
        let created = try await conn.send("Target.createTarget", ["url": "about:blank"])
        guard let targetID = created["targetId"] as? String else { throw CDPError("无法创建浏览器标签页") }
        let attached = try await conn.send("Target.attachToTarget", ["targetId": targetID, "flatten": true])
        guard let sessionID = attached["sessionId"] as? String else { throw CDPError("无法连接浏览器标签页") }
        let page = BrowserPage(key: key, targetID: targetID, sessionID: sessionID)
        pages[key] = page
        try await conn.send("Page.enable", sessionID: sessionID)
        try await conn.send("Page.addScriptToEvaluateOnNewDocument", ["source": BrowserSnapshot.sameTabScript], sessionID: sessionID)
        if let ua = userAgent {
            var override: [String: Any] = ["userAgent": ua, "acceptLanguage": BrowserFingerprint.acceptLanguage, "platform": "MacIntel"]
            if let uaMetadata { override["userAgentMetadata"] = uaMetadata }
            _ = try? await conn.send("Emulation.setUserAgentOverride", override, sessionID: sessionID)
        }
        _ = try? await conn.send("Page.addScriptToEvaluateOnNewDocument", ["source": BrowserFingerprint.stealthScript], sessionID: sessionID)
        updateScreencasts()
        onChange?()
        return page
    }

    // MARK: Viewport (floating window)

    private var viewportTasks: [UUID: Task<Void, Never>] = [:]

    /// Debounced: re-lays the page out at the canvas size (nil restores the default viewport).
    func scheduleViewport(_ key: UUID, canvas: CGSize?) {
        viewportTasks[key]?.cancel()
        viewportTasks[key] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            await self?.setViewport(key, canvas: canvas)
        }
    }

    func setViewport(_ key: UUID, canvas: CGSize?) async {
        guard let page = pages[key], let connection else { return }
        let target = canvas.flatMap { BrowserGeometry.viewport(for: $0) }
        if canvas != nil && target == nil { return }
        guard page.viewport != target else { return }
        page.viewport = target
        if let target {
            _ = try? await connection.send("Emulation.setDeviceMetricsOverride",
                                           ["width": Int(target.width), "height": Int(target.height), "deviceScaleFactor": 1, "mobile": false],
                                           sessionID: page.sessionID, timeout: 5)
        } else {
            _ = try? await connection.send("Emulation.clearDeviceMetricsOverride", sessionID: page.sessionID, timeout: 5)
        }
    }

    /// Back to the default viewport for every page (docking the floating window).
    func resetViewports() {
        for key in pages.keys { scheduleViewport(key, canvas: nil) }
    }

    func closePage(_ key: UUID) async {
        guard let page = pages.removeValue(forKey: key) else { return }
        _ = try? await connection?.send("Target.closeTarget", ["targetId": page.targetID], timeout: 5)
        onChange?()
    }

    // MARK: Events

    private func page(forSession sessionID: String?) -> BrowserPage? {
        guard let sessionID else { return nil }
        return pages.values.first { $0.sessionID == sessionID }
    }

    private func handleEvent(_ method: String, _ params: [String: Any], _ sessionID: String?) {
        switch method {
        case "Page.screencastFrame":
            guard let page = page(forSession: sessionID) else { return }
            if let ack = params["sessionId"] as? Int {
                Task { _ = try? await connection?.send("Page.screencastFrameAck", ["sessionId": ack], sessionID: page.sessionID, timeout: 5) }
            }
            if let b64 = params["data"] as? String, let data = Data(base64Encoded: b64) {
                page.frame = data
                page.frameCount += 1
                if let meta = params["metadata"] as? [String: Any] {
                    if let w = meta["deviceWidth"] as? Double, w > 0 { page.frameWidth = w }
                    if let h = meta["deviceHeight"] as? Double, h > 0 { page.frameHeight = h }
                }
                onFrame?(page.key)
            }
        case "Page.frameNavigated":
            guard let page = page(forSession: sessionID), let frame = params["frame"] as? [String: Any],
                  frame["parentId"] == nil, let url = frame["url"] as? String else { return }
            page.url = url
            refreshHistory(page)
            onChange?()
        case "Page.javascriptDialogOpening":
            guard let page = page(forSession: sessionID) else { return }
            let type = params["type"] as? String ?? "alert"
            let message = params["message"] as? String ?? ""
            let accept = type == "alert" || type == "beforeunload"
            page.dialogNote = accept ? "页面弹窗「\(message.prefix(120))」已自动关闭。"
                : "页面弹出确认框「\(message.prefix(120))」，已自动取消；如需确认请让用户接管。"
            Task { _ = try? await connection?.send("Page.handleJavaScriptDialog", ["accept": accept], sessionID: page.sessionID, timeout: 5) }
        case "Target.targetInfoChanged", "Target.targetCreated":
            guard let info = params["targetInfo"] as? [String: Any], let targetID = info["targetId"] as? String else { return }
            if let page = pages.values.first(where: { $0.targetID == targetID }) {
                page.title = info["title"] as? String ?? page.title
                if let url = info["url"] as? String, !url.isEmpty { page.url = url }
                onChange?()
            } else if info["type"] as? String == "page", let opener = info["openerId"] as? String,
                      let page = pages.values.first(where: { $0.targetID == opener }),
                      let url = info["url"] as? String, !url.isEmpty, url != "about:blank" {
                // A popup escaped the same-tab script: open it in the conversation's tab instead.
                Task {
                    _ = try? await connection?.send("Target.closeTarget", ["targetId": targetID], timeout: 5)
                    _ = try? await connection?.send("Page.navigate", ["url": url], sessionID: page.sessionID)
                }
            }
        case "Target.targetDestroyed", "Target.detachedFromTarget":
            let targetID = params["targetId"] as? String
            if let key = pages.first(where: { $0.value.targetID == targetID || $0.value.sessionID == (params["sessionId"] as? String) })?.key {
                pages[key] = nil
                onChange?()
            }
        default:
            break
        }
    }

    private func refreshHistory(_ page: BrowserPage) {
        Task {
            guard let history = try? await connection?.send("Page.getNavigationHistory", sessionID: page.sessionID, timeout: 5),
                  let index = history["currentIndex"] as? Int, let entries = history["entries"] as? [[String: Any]] else { return }
            page.canGoBack = index > 0
            page.canGoForward = index < entries.count - 1
            onChange?()
        }
    }

    private func updateScreencasts() {
        guard let connection else { return }
        for page in pages.values {
            let want = page.key == visibleKey
            guard want != page.screencasting else { continue }
            page.screencasting = want
            let session = page.sessionID
            Task {
                if want {
                    _ = try? await connection.send("Page.startScreencast",
                                               ["format": "jpeg", "quality": 70, "maxWidth": 1600, "maxHeight": 1200, "everyNthFrame": 1],
                                               sessionID: session)
                } else {
                    _ = try? await connection.send("Page.stopScreencast", sessionID: session)
                }
            }
        }
    }

    // MARK: Control

    func setController(_ key: UUID, _ controller: BrowserController) {
        guard let page = pages[key] else { return }
        page.controller = controller
        if controller == .user { page.userActed = true } else { page.handoffReason = nil }
        onChange?()
    }

    /// Waits while the user holds control. Returns true when it had to wait.
    func waitForAIControl(_ key: UUID) async throws -> Bool {
        var waited = false
        while let page = pages[key], page.controller == .user {
            waited = true
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        return waited
    }

    // MARK: Helpers

    private func conn() throws -> CDPConnection {
        guard let connection, !connection.isClosed else { throw CDPError("浏览器未运行") }
        return connection
    }

    func evaluate(_ page: BrowserPage, _ expression: String, timeout: TimeInterval = 15) async throws -> Any? {
        let result = try await conn().send("Runtime.evaluate",
                                           ["expression": expression, "returnByValue": true, "awaitPromise": true],
                                           sessionID: page.sessionID, timeout: timeout)
        if let details = result["exceptionDetails"] as? [String: Any] {
            let text = ((details["exception"] as? [String: Any])?["description"] as? String) ?? (details["text"] as? String) ?? "脚本错误"
            throw CDPError("页面脚本出错：\(text.prefix(200))")
        }
        return (result["result"] as? [String: Any])?["value"]
    }

    func waitForLoad(_ page: BrowserPage, timeout: TimeInterval = 15) async {
        let start = Date()
        _ = try? await Task.sleep(nanoseconds: 300_000_000)
        while Date().timeIntervalSince(start) < timeout {
            let state = (try? await evaluate(page, "document.readyState", timeout: 3)) as? String
            if state == "complete" || (state == "interactive" && Date().timeIntervalSince(start) > 3) { break }
            _ = try? await Task.sleep(nanoseconds: 250_000_000)
        }
        _ = try? await Task.sleep(nanoseconds: 400_000_000)
    }

    private func status(_ page: BrowserPage) -> String {
        "当前页面：\(page.title.isEmpty ? "（无标题）" : page.title)\nURL：\(page.url)"
            + (BrowserSafety.looksLikeLoginPage(url: page.url, title: page.title)
               ? "\n⚠️ 这是登录/验证页面。不要尝试填写账号或密码，请调用 browser_handoff 请用户登录或完成验证后再继续。" : "")
    }

    /// Notes for the model about things that happened outside its actions.
    private func notes(_ page: BrowserPage, waited: Bool) -> String {
        var out: [String] = []
        if waited || page.userActed { out.append("（用户刚才接管过浏览器，页面可能已变化，请重新 browser_snapshot。）") }
        page.userActed = false
        if let d = page.dialogNote { out.append(d); page.dialogNote = nil }
        return out.isEmpty ? "" : out.joined(separator: "\n") + "\n"
    }

    private func begin(_ key: UUID) async throws -> (BrowserPage, Bool) {
        let waited = try await waitForAIControl(key)
        let page = try await ensurePage(key)
        onActivate?(key)
        return (page, waited)
    }

    // MARK: Model actions

    func navigate(_ key: UUID, to raw: String) async throws -> String {
        guard let url = BrowserURL.normalize(raw) else { throw CDPError("无效网址：\(raw)") }
        let (page, waited) = try await begin(key)
        let result = try await conn().send("Page.navigate", ["url": url.absoluteString], sessionID: page.sessionID)
        if let error = result["errorText"] as? String, !error.isEmpty { throw CDPError("打开失败：\(error)") }
        await waitForLoad(page)
        page.lastSnapshot = nil
        return notes(page, waited: waited) + "已打开。\n" + status(page) + "\n下一步用 browser_snapshot 查看可交互元素。"
    }

    func snapshot(_ key: UUID, maxChars: Int = 12_000) async throws -> String {
        let (page, waited) = try await begin(key)
        guard let json = try await evaluate(page, BrowserSnapshot.script) as? String, let snap = BrowserSnapshot.parse(json) else {
            throw CDPError("无法读取页面结构")
        }
        page.lastSnapshot = snap
        page.url = snap.url
        if !snap.title.isEmpty { page.title = snap.title }
        return notes(page, waited: waited) + snap.format(maxChars: maxChars)
    }

    struct Located: Decodable { var x: Double; var y: Double; var text: String; var tag: String; var type: String; var name: String; var autocomplete: String; var reachable: Bool }

    func locate(_ page: BrowserPage, ref: Int) async throws -> Located {
        guard let json = try await evaluate(page, BrowserSnapshot.locateScript(ref: ref)) as? String, json != "null",
              let located = try? JSONDecoder().decode(Located.self, from: Data(json.utf8)) else {
            throw CDPError("找不到元素 [\(ref)]（页面可能已变化），请重新 browser_snapshot。")
        }
        return located
    }

    func label(_ page: BrowserPage, ref: Int, live: String) -> String {
        let stored = page.lastSnapshot?.refIndex[ref]?.text ?? ""
        return live.isEmpty ? stored : live
    }

    private func mouseClick(_ page: BrowserPage, x: Double, y: Double, clickCount: Int = 1) async throws {
        let c = try conn()
        try await c.send("Input.dispatchMouseEvent", ["type": "mouseMoved", "x": x, "y": y], sessionID: page.sessionID)
        try await c.send("Input.dispatchMouseEvent", ["type": "mousePressed", "x": x, "y": y, "button": "left", "buttons": 1, "clickCount": clickCount], sessionID: page.sessionID)
        try await c.send("Input.dispatchMouseEvent", ["type": "mouseReleased", "x": x, "y": y, "button": "left", "buttons": 0, "clickCount": clickCount], sessionID: page.sessionID)
    }

    /// confirm is asked when the element looks like a final payment / order button.
    func click(_ key: UUID, ref: Int, confirm: (String) async -> Bool) async throws -> String {
        let (page, waited) = try await begin(key)
        let target = try await locate(page, ref: ref)
        let text = label(page, ref: ref, live: target.text)
        if BrowserSafety.isPaymentAction(text) {
            guard await confirm(text) else {
                throw CDPError("已拦截：[\(ref)]「\(text)」看起来是支付/下单操作。请调用 browser_handoff 请用户接管后自行完成。")
            }
        }
        let before = page.url
        if target.reachable {
            try await mouseClick(page, x: target.x, y: target.y)
        } else {
            _ = try await evaluate(page, "(() => { const el = document.querySelector('[data-hs-ref=\"\(ref)\"]'); if (el) el.click(); return !!el; })()")
        }
        _ = try? await Task.sleep(nanoseconds: 600_000_000)
        if let state = (try? await evaluate(page, "document.readyState", timeout: 3)) as? String, state != "complete" || page.url != before {
            await waitForLoad(page)
        }
        page.lastSnapshot = nil
        return notes(page, waited: waited) + "已点击 [\(ref)]「\(text)」。\n" + status(page)
    }

    func type(_ key: UUID, ref: Int, text: String, submit: Bool) async throws -> String {
        let (page, waited) = try await begin(key)
        let target = try await locate(page, ref: ref)
        let elementLabel = label(page, ref: ref, live: target.text)
        let stored = page.lastSnapshot?.refIndex[ref]
        if BrowserSafety.isSensitiveField(type: target.type, name: target.name, autocomplete: target.autocomplete,
                                          label: [elementLabel, stored?.placeholder ?? ""].joined(separator: " ")) {
            throw CDPError("已拦截：[\(ref)] 是密码/银行卡/验证码类输入框，不能由模型填写。请调用 browser_handoff 请用户接管。")
        }
        if target.reachable { try await mouseClick(page, x: target.x, y: target.y) }
        _ = try await evaluate(page, BrowserSnapshot.focusScript(ref: ref))
        try await conn().send("Input.insertText", ["text": text], sessionID: page.sessionID)
        if submit {
            for event in BrowserKeys.events(for: BrowserKeys.named("enter")!) {
                try await conn().send("Input.dispatchKeyEvent", event, sessionID: page.sessionID)
            }
            _ = try? await Task.sleep(nanoseconds: 600_000_000)
            await waitForLoad(page)
        }
        page.lastSnapshot = nil
        return notes(page, waited: waited) + "已在 [\(ref)] 输入 \(text.count) 个字符\(submit ? "并回车" : "")。\n" + status(page)
    }

    func pressKey(_ key: UUID, name: String) async throws -> String {
        guard let k = BrowserKeys.named(name) else {
            throw CDPError("不支持的按键：\(name)。可用：Enter, Tab, Escape, Backspace, Delete, ArrowUp/Down/Left/Right, PageUp, PageDown, Home, End, Space")
        }
        let (page, waited) = try await begin(key)
        for event in BrowserKeys.events(for: k) { try await conn().send("Input.dispatchKeyEvent", event, sessionID: page.sessionID) }
        _ = try? await Task.sleep(nanoseconds: 400_000_000)
        return notes(page, waited: waited) + "已按下 \(k.key)。\n" + status(page)
    }

    func scroll(_ key: UUID, down: Bool, amount: Int?) async throws -> String {
        let (page, waited) = try await begin(key)
        let dy = Double(amount ?? Int(page.frameHeight * 0.8)) * (down ? 1 : -1)
        try await conn().send("Input.dispatchMouseEvent",
                              ["type": "mouseWheel", "x": page.frameWidth / 2, "y": page.frameHeight / 2, "deltaX": 0, "deltaY": dy],
                              sessionID: page.sessionID)
        _ = try? await Task.sleep(nanoseconds: 500_000_000)
        let y = (try? await evaluate(page, "Math.round(scrollY) + ' / ' + Math.round(document.documentElement.scrollHeight - innerHeight)", timeout: 3)) as? String
        page.lastSnapshot = nil
        return notes(page, waited: waited) + "已向\(down ? "下" : "上")滚动 \(Int(abs(dy))) 像素（滚动位置 \(y ?? "?")）。元素编号已失效，请重新 browser_snapshot。"
    }

    func back(_ key: UUID) async throws -> String {
        let (page, waited) = try await begin(key)
        let history = try await conn().send("Page.getNavigationHistory", sessionID: page.sessionID)
        guard let index = history["currentIndex"] as? Int, let entries = history["entries"] as? [[String: Any]], index > 0,
              let entryID = entries[index - 1]["id"] as? Int else { throw CDPError("没有可后退的页面") }
        try await conn().send("Page.navigateToHistoryEntry", ["entryId": entryID], sessionID: page.sessionID)
        await waitForLoad(page)
        page.lastSnapshot = nil
        return notes(page, waited: waited) + "已后退。\n" + status(page)
    }

    func forward(_ key: UUID) async throws {
        guard let page = pages[key] else { return }
        let history = try await conn().send("Page.getNavigationHistory", sessionID: page.sessionID)
        guard let index = history["currentIndex"] as? Int, let entries = history["entries"] as? [[String: Any]], index + 1 < entries.count,
              let entryID = entries[index + 1]["id"] as? Int else { return }
        try await conn().send("Page.navigateToHistoryEntry", ["entryId": entryID], sessionID: page.sessionID)
    }

    func reload(_ key: UUID) async throws {
        guard let page = pages[key] else { return }
        try await conn().send("Page.reload", sessionID: page.sessionID)
    }

    func screenshot(_ key: UUID) async throws -> Data {
        let (page, _) = try await begin(key)
        let result = try await conn().send("Page.captureScreenshot", ["format": "jpeg", "quality": 75], sessionID: page.sessionID)
        guard let b64 = result["data"] as? String, let data = Data(base64Encoded: b64) else { throw CDPError("截图失败") }
        return data
    }

    func wait(_ key: UUID, seconds: Double, text: String?) async throws -> String {
        let (page, waited) = try await begin(key)
        let limit = min(max(seconds, 0.5), 30)
        let start = Date()
        if let text, !text.isEmpty {
            let literal = String(decoding: (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8), as: UTF8.self)
            while Date().timeIntervalSince(start) < limit {
                if (try? await evaluate(page, "(document.body && document.body.innerText || '').includes(\(literal)[0])", timeout: 3)) as? Bool == true {
                    return notes(page, waited: waited) + "已出现文字「\(text)」。\n" + status(page)
                }
                try await Task.sleep(nanoseconds: 400_000_000)
            }
            return notes(page, waited: waited) + "等待 \(Int(limit)) 秒后仍未出现「\(text)」。\n" + status(page)
        }
        try await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
        return notes(page, waited: waited) + "已等待 \(Int(limit)) 秒。\n" + status(page)
    }

    /// Hands control to the user and waits until they give it back.
    func handoff(_ key: UUID, reason: String) async throws -> String {
        let page = try await ensurePage(key)
        page.controller = .user
        page.handoffReason = reason
        onActivate?(key)
        onChange?()
        _ = try await waitForAIControl(key)
        page.userActed = false
        page.lastSnapshot = nil
        return "用户已完成操作并交还控制。\n" + status(page) + "\n请先 browser_snapshot 再继续。"
    }

    // MARK: User input (take-over)

    func userMouse(_ key: UUID, type: String, x: Double, y: Double, button: String = "left", clickCount: Int = 1, modifiers: Int = 0) {
        guard let page = pages[key], let connection else { return }
        var params: [String: Any] = ["type": type, "x": x, "y": y, "modifiers": modifiers]
        if type != "mouseMoved" {
            params["button"] = button
            params["clickCount"] = clickCount
            params["buttons"] = type == "mousePressed" ? 1 : 0
        }
        Task { _ = try? await connection.send("Input.dispatchMouseEvent", params, sessionID: page.sessionID, timeout: 5) }
    }

    func userWheel(_ key: UUID, x: Double, y: Double, deltaX: Double, deltaY: Double) {
        guard let page = pages[key], let connection else { return }
        Task {
            _ = try? await connection.send("Input.dispatchMouseEvent",
                                       ["type": "mouseWheel", "x": x, "y": y, "deltaX": deltaX, "deltaY": deltaY], sessionID: page.sessionID, timeout: 5)
        }
    }

    func userKey(_ key: UUID, name: String, modifiers: Int = 0, commands: [String] = []) {
        guard let page = pages[key], let connection, let k = BrowserKeys.named(name) else { return }
        var events = BrowserKeys.events(for: k, modifiers: modifiers)
        if !commands.isEmpty { events[0]["commands"] = commands }
        Task { for e in events { _ = try? await connection.send("Input.dispatchKeyEvent", e, sessionID: page.sessionID, timeout: 5) } }
    }

    /// Shortcut with a character key (⌘A / ⌘C / ⌘X / ⌘Z) executed as an editing command.
    func userCommand(_ key: UUID, command: String) {
        guard let page = pages[key], let connection else { return }
        Task {
            _ = try? await connection.send("Input.dispatchKeyEvent", ["type": "rawKeyDown", "key": "", "commands": [command]], sessionID: page.sessionID, timeout: 5)
            _ = try? await connection.send("Input.dispatchKeyEvent", ["type": "keyUp", "key": ""], sessionID: page.sessionID, timeout: 5)
        }
    }

    func userInsertText(_ key: UUID, _ text: String) {
        guard let page = pages[key], let connection, !text.isEmpty else { return }
        Task { _ = try? await connection.send("Input.insertText", ["text": text], sessionID: page.sessionID, timeout: 5) }
    }

    func selectedText(_ key: UUID) async -> String? {
        guard let page = pages[key] else { return nil }
        return (try? await evaluate(page, "String(getSelection ? getSelection() : '')", timeout: 3)) as? String
    }

    /// User typed an address in the panel.
    func userNavigate(_ key: UUID, to raw: String) async {
        do {
            guard let url = BrowserURL.normalize(raw) else { return }
            let page = try await ensurePage(key)
            try await conn().send("Page.navigate", ["url": url.absoluteString], sessionID: page.sessionID)
            page.userActed = true
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        onChange?()
    }

    func downloadChrome() async {
        do {
            _ = try await BrowserLauncher.downloadChromeForTesting(supportDir: supportDir) { [weak self] text in
                Task { @MainActor in self?.downloadStatus = text; self?.onChange?() }
            }
            downloadStatus = "Chrome for Testing 已就绪"
        } catch {
            downloadStatus = "下载失败：\(error.localizedDescription)"
        }
        onChange?()
    }
}
