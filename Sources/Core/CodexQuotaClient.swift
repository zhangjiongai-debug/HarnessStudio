import Foundation

/// One short-lived stdio session. Only Codex itself accesses its login.
enum CodexQuotaClient {
    enum Failure: LocalizedError {
        case missing, login, mismatch, unavailable, noWindows

        var errorDescription: String? {
            switch self {
            case .missing: return "未找到 Codex，请安装 ChatGPT 或 Codex CLI。"
            case .login: return "请在 Codex 中使用 ChatGPT 账号登录。"
            case .mismatch: return "无法确认账号一致，请检查 Codex 和当前 ChatGPT 配置的登录邮箱。"
            case .unavailable: return "无法读取 Codex 额度，请检查网络和 Codex 版本后重试。"
            case .noWindows: return "Codex 未返回有效的 5 小时或每周额度。"
            }
        }
    }

    static func matches(_ account: JSONValue?, email: String) -> Bool {
        guard account?["type"] == "chatgpt", case .string(let actual) = account?["email"],
              !email.isEmpty else { return false }
        return email.caseInsensitiveCompare(actual) == .orderedSame
    }

    static func windows(_ result: JSONValue, now: Date = Date()) -> [Int: ChatGPTQuota] {
        guard let bucket = result["rateLimitsByLimitId"]?["codex"] ?? result["rateLimits"],
              bucket["limitId"]?.stringValue.map({ $0 == "codex" }) ?? true else { return [:] }
        var values: [Int: ChatGPTQuota] = [:]
        for key in ["primary", "secondary"] {
            guard let window = bucket[key], let duration = window["windowDurationMins"]?.doubleValue,
                  duration == 300 || duration == 10080, let used = window["usedPercent"]?.doubleValue,
                  (0...100).contains(used) else { continue }
            let timestamp = window["resetsAt"]?.doubleValue
            if let timestamp, !(now.timeIntervalSince1970..<253402300800).contains(timestamp) { continue }
            let quota = ChatGPTQuota(used: used, reset: timestamp.map(Date.init(timeIntervalSince1970:)), received: now)
            if quota.valid(at: now) { values[Int(duration)] = quota }
        }
        return values
    }

    static func read(email: String) async throws -> [Int: ChatGPTQuota] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let paths = ["/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
                     "/Applications/Codex.app/Contents/Resources/codex",
                     "/opt/homebrew/bin/codex", "/usr/local/bin/codex", home.path + "/.local/bin/codex"]
        guard let path = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else { throw Failure.missing }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.currentDirectoryURL = home
        process.arguments = ["app-server"]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (environment["PATH"] ?? "/usr/bin:/bin")
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let writer = input.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        let timeout = Task {
            try await Task.sleep(for: .seconds(20))
            if process.isRunning { process.terminate() }
        }
        defer {
            timeout.cancel()
            try? writer.close()
            if process.isRunning { process.terminate() }
        }
        func send(_ message: JSONValue) throws {
            try writer.write(contentsOf: message.jsonData() + Data([10]))
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "HarnessStudio", "version": "1"]]])
            var expected = 1
            for try await line in output.fileHandleForReading.bytes.lines {
                try Task.checkCancellation()
                guard let reply = JSONValue.parse(line), reply["id"]?.doubleValue == Double(expected),
                      reply["method"] == nil else { continue }
                guard let result = reply["result"] else { throw Failure.unavailable }
                switch expected {
                case 1:
                    try send(["method": "initialized"])
                    try send(["id": 2, "method": "account/read", "params": ["refreshToken": false]])
                case 2:
                    guard result["account"]?["type"] == "chatgpt" else { throw Failure.login }
                    guard matches(result["account"], email: email) else { throw Failure.mismatch }
                    try send(["id": 3, "method": "account/rateLimits/read", "params": [:]])
                default:
                    let values = windows(result)
                    guard !values.isEmpty else { throw Failure.noWindows }
                    return values
                }
                expected += 1
            }
            throw Failure.unavailable
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
