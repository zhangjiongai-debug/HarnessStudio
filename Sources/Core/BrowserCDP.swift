import Foundation

// MARK: - Chrome DevTools Protocol wire format

/// Encodes commands and decodes responses/events of the Chrome DevTools Protocol (CDP).
enum CDP {
    static func encode(id: Int, method: String, params: [String: Any] = [:], sessionID: String? = nil) throws -> Data {
        var object: [String: Any] = ["id": id, "method": method, "params": params]
        if let sessionID { object["sessionId"] = sessionID }
        return try JSONSerialization.data(withJSONObject: object)
    }

    enum Incoming {
        case response(id: Int, result: [String: Any], error: String?)
        case event(method: String, params: [String: Any], sessionID: String?)
    }

    static func decode(_ data: Data) -> Incoming? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let id = object["id"] as? Int {
            var message: String?
            if let error = object["error"] as? [String: Any] {
                message = (error["message"] as? String) ?? "CDP error"
                if let detail = error["data"] as? String, !detail.isEmpty { message! += ": " + detail }
            }
            return .response(id: id, result: object["result"] as? [String: Any] ?? [:], error: message)
        }
        if let method = object["method"] as? String {
            return .event(method: method, params: object["params"] as? [String: Any] ?? [:], sessionID: object["sessionId"] as? String)
        }
        return nil
    }

    /// Chrome writes "<port>\n/devtools/browser/<id>" to <user-data-dir>/DevToolsActivePort.
    static func parseDevToolsActivePort(_ text: String) -> (port: Int, path: String)? {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count >= 2, let port = Int(lines[0]), port > 0, port < 65536,
              lines[1].hasPrefix("/devtools/browser/") else { return nil }
        return (port, lines[1])
    }
}

struct CDPError: Error, LocalizedError {
    var message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

// MARK: - WebSocket connection

/// One CDP websocket (browser endpoint, flattened sessions). Thread-safe; events arrive on a
/// background queue through onEvent.
final class CDPConnection: @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let lock = NSLock()
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var closed = false
    var onEvent: ((String, [String: Any], String?) -> Void)?
    var onClose: (() -> Void)?

    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }

    init(url: URL) {
        let config = URLSessionConfiguration.default
        config.connectionProxyDictionary = [:]   // localhost only; never through a system proxy
        session = URLSession(configuration: config)
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = 64 * 1024 * 1024
        task.resume()
        receive()
    }

    private func receive() {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure:
                self.fail()
            case .success(let message):
                var data: Data?
                switch message {
                case .data(let d): data = d
                case .string(let s): data = Data(s.utf8)
                @unknown default: data = nil
                }
                if let data, let incoming = CDP.decode(data) { self.handle(incoming) }
                self.receive()
            }
        }
    }

    private func handle(_ incoming: CDP.Incoming) {
        switch incoming {
        case .response(let id, let result, let error):
            lock.lock(); let continuation = pending.removeValue(forKey: id); lock.unlock()
            if let error { continuation?.resume(throwing: CDPError(error)) } else { continuation?.resume(returning: result) }
        case .event(let method, let params, let sessionID):
            onEvent?(method, params, sessionID)
        }
    }

    @discardableResult
    func send(_ method: String, _ params: [String: Any] = [:], sessionID: String? = nil, timeout: TimeInterval = 30) async throws -> [String: Any] {
        let (id, isClosed) = allocateID()
        if isClosed { throw CDPError("浏览器连接已断开") }
        let data = try CDP.encode(id: id, method: method, params: params, sessionID: sessionID)
        return try await withCheckedThrowingContinuation { continuation in
            register(id, continuation)
            task.send(.string(String(decoding: data, as: UTF8.self))) { [weak self] error in
                if let error { self?.resolve(id, error: error) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.resolve(id, error: CDPError("浏览器响应超时：\(method)"))
            }
        }
    }

    /// Fire-and-forget command, waiting (bounded) until the frame is handed to the socket. Used for Browser.close at app exit.
    func sendAndWait(_ method: String, timeout: TimeInterval = 2) {
        let (id, isClosed) = allocateID()
        guard !isClosed, let data = try? CDP.encode(id: id, method: method, params: [:], sessionID: nil) else { return }
        let done = DispatchSemaphore(value: 0)
        task.send(.string(String(decoding: data, as: UTF8.self))) { _ in done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    private func allocateID() -> (Int, Bool) {
        lock.lock(); defer { lock.unlock() }
        let id = nextID
        nextID += 1
        return (id, closed)
    }

    private func register(_ id: Int, _ continuation: CheckedContinuation<[String: Any], Error>) {
        lock.lock(); pending[id] = continuation; lock.unlock()
    }

    private func resolve(_ id: Int, error: Error) {
        lock.lock(); let continuation = pending.removeValue(forKey: id); lock.unlock()
        continuation?.resume(throwing: error)
    }

    private func fail() {
        lock.lock()
        let wasClosed = closed
        closed = true
        let all = pending
        pending = [:]
        lock.unlock()
        for continuation in all.values { continuation.resume(throwing: CDPError("浏览器连接已断开")) }
        if !wasClosed { onClose?() }
    }

    func close() {
        task.cancel(with: .goingAway, reason: nil)
        fail()
        session.invalidateAndCancel()
    }
}

// MARK: - Launching Chrome

enum BrowserLauncher {
    static func chromeForTestingDir(supportDir: URL) -> URL {
        supportDir.appendingPathComponent("browser/chrome-for-testing", isDirectory: true)
    }

    /// Installed Chrome / Chromium / Edge first, then a downloaded Chrome for Testing.
    static func candidates(supportDir: URL) -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var list: [String] = []
        for base in ["/Applications", home + "/Applications"] {
            list += [
                base + "/Google Chrome.app/Contents/MacOS/Google Chrome",
                base + "/Chromium.app/Contents/MacOS/Chromium",
                base + "/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
                base + "/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
                base + "/Brave Browser.app/Contents/MacOS/Brave Browser",
            ]
        }
        let cft = chromeForTestingDir(supportDir: supportDir)
        for arch in ["mac-arm64", "mac-x64"] {
            list.append(cft.appendingPathComponent("chrome-\(arch)/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing").path)
        }
        return list
    }

    static func findExecutable(supportDir: URL) -> String? {
        candidates(supportDir: supportDir).first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func arguments(userDataDir: URL, headless: Bool = true) -> [String] {
        var args = [
            "--remote-debugging-port=0",
            "--remote-allow-origins=*",
            "--user-data-dir=\(userDataDir.path)",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-blink-features=AutomationControlled",
            "--disable-background-timer-throttling",
            "--disable-backgrounding-occluded-windows",
            "--disable-renderer-backgrounding",
            "--window-size=1280,860",
            "--lang=zh-CN",
            "--restore-last-session",   // keeps session cookies (e.g. Taobao cookie2) across restarts
        ]
        if headless { args.append("--headless=new") }
        args.append("about:blank")
        return args
    }

    static func browserEndpoint(userDataDir: URL) -> URL? {
        let file = userDataDir.appendingPathComponent("DevToolsActivePort")
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let parsed = CDP.parseDevToolsActivePort(text) else { return nil }
        return URL(string: "ws://127.0.0.1:\(parsed.port)\(parsed.path)")
    }

    /// True when something answers on the endpoint's HTTP port (a Chrome still running with this profile).
    static func isAlive(_ endpoint: URL) async -> Bool {
        guard let port = endpoint.port, let url = URL(string: "http://127.0.0.1:\(port)/json/version") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 1.5)
        request.httpMethod = "GET"
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let ws = object["webSocketDebuggerUrl"] as? String else { return false }
        return ws.hasSuffix(endpoint.path)
    }

    /// Reuses a live Chrome on this profile, else launches one and waits for DevToolsActivePort.
    static func launch(executable: String, userDataDir: URL, headless: Bool = true) async throws -> (Process?, URL) {
        try FileManager.default.createDirectory(at: userDataDir, withIntermediateDirectories: true)
        if let endpoint = browserEndpoint(userDataDir: userDataDir), await isAlive(endpoint) { return (nil, endpoint) }
        try? FileManager.default.removeItem(at: userDataDir.appendingPathComponent("DevToolsActivePort"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments(userDataDir: userDataDir, headless: headless)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if let endpoint = browserEndpoint(userDataDir: userDataDir) { return (process, endpoint) }
            if !process.isRunning { break }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        if process.isRunning { process.terminate() }
        throw CDPError("浏览器启动失败（未拿到调试端口）：\(executable)")
    }

    /// Downloads the current stable Chrome for Testing for this Mac into Application Support.
    static func downloadChromeForTesting(supportDir: URL, progress: @escaping @Sendable (String) -> Void) async throws -> String {
        let feed = URL(string: "https://googlechromelabs.github.io/chrome-for-testing/last-known-good-versions-with-downloads.json")!
        progress("正在查询 Chrome for Testing 版本…")
        let (data, _) = try await URLSession.shared.data(from: feed)
        #if arch(arm64)
        let platform = "mac-arm64"
        #else
        let platform = "mac-x64"
        #endif
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let stable = (root["channels"] as? [String: Any])?["Stable"] as? [String: Any],
              let downloads = (stable["downloads"] as? [String: Any])?["chrome"] as? [[String: Any]],
              let urlString = downloads.first(where: { $0["platform"] as? String == platform })?["url"] as? String,
              let url = URL(string: urlString) else { throw CDPError("无法解析 Chrome for Testing 下载地址") }
        progress("正在下载 Chrome for Testing \(stable["version"] as? String ?? "")（约 150 MB）…")
        let (zip, _) = try await URLSession.shared.download(from: url)
        let dest = chromeForTestingDir(supportDir: supportDir)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        progress("正在解压…")
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zip.path, dest.path]
        try unzip.run()
        unzip.waitUntilExit()
        try? FileManager.default.removeItem(at: zip)
        guard unzip.terminationStatus == 0, let exe = findExecutable(supportDir: supportDir), exe.hasPrefix(dest.path) else {
            throw CDPError("Chrome for Testing 解压失败")
        }
        progress("Chrome for Testing 已就绪")
        return exe
    }
}
