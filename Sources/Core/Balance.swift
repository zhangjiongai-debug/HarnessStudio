import Foundation
import CryptoKit
import Security

/// Vendors whose account balance can be shown next to a model in the picker.
/// The vendor is detected from the profile's Base URL host (see `detect`).
enum BalanceProvider: String, CaseIterable, Sendable {
    case deepseek, minimax, glm, qwen, xai

    var displayName: String {
        switch self {
        case .deepseek: return "DeepSeek"
        case .minimax: return "MiniMax"
        case .glm: return "GLM（智谱）"
        case .qwen: return "千问（百炼）"
        case .xai: return "xAI"
        }
    }

    /// DeepSeek / MiniMax / GLM are queried with the profile's own model API key; Qwen and xAI need extra credentials.
    var usesModelKey: Bool {
        switch self {
        case .deepseek, .minimax, .glm: return true
        case .qwen, .xai: return false
        }
    }

    /// Detects the vendor from a profile's Base URL. nil = no balance support (e.g. Gemini, OpenAI, Kimi).
    static func detect(baseURL: String) -> BalanceProvider? {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host = URL(string: trimmed)?.host?.lowercased(), !host.isEmpty else { return nil }
        func on(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        if on("deepseek.com") { return .deepseek }
        if on("minimax.cn") || on("minimaxi.com") { return .minimax }
        if on("bigmodel.cn") { return .glm }
        if on("aliyuncs.com") || host.contains("dashscope") { return .qwen }
        if on("x.ai") { return .xai }
        return nil
    }

    static func detect(profile: ProviderProfile) -> BalanceProvider? {
        // ChatGPT login bills the user's ChatGPT plan: there is no balance to show.
        profile.kind == .chatGPT ? nil : detect(baseURL: profile.baseURL)
    }
}

struct BalanceAmount: Equatable, Sendable {
    let currency: String
    let value: String

    var display: String {
        let symbol: String
        switch currency.uppercased() {
        case "CNY": symbol = "¥"
        case "USD": symbol = "$"
        case "JPY": symbol = "JP¥"
        default: symbol = currency.isEmpty ? "" : currency + " "
        }
        if value.hasPrefix("-") { return "-" + symbol + value.dropFirst() }
        return symbol + value
    }
}

struct BalanceResult: Equatable, Sendable {
    var amounts: [BalanceAmount]
    var note: String?

    var display: String { amounts.map(\.display).joined(separator: " / ") }
}

enum BalanceState: Equatable, Sendable {
    /// Qwen / xAI without the extra credentials filled in.
    case notConfigured
    case loading
    case ok(BalanceResult)
    case failed(String)
}

struct BalanceError: Error, Equatable, Sendable {
    let message: String
}

/// Request building, response parsing and fetching for each vendor.
/// Request/parse are pure (no I/O) so they can be tested with canned JSON.
enum BalanceAPI {
    // MARK: Requests

    /// `credentials` keys: deepseek/minimax/glm → `apiKey`; qwen → `accessKeyId`, `accessKeySecret`; xai → `managementKey`, `teamID`.
    static func request(
        for provider: BalanceProvider,
        credentials c: [String: String],
        now: Date = Date(),
        nonce: String = UUID().uuidString
    ) throws -> URLRequest {
        func need(_ key: String) throws -> String {
            guard let v = c[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else {
                throw BalanceError(message: "未配置")
            }
            return v
        }
        func bearer(_ url: String, key: String) throws -> URLRequest {
            var r = URLRequest(url: URL(string: url)!, timeoutInterval: 15)
            r.httpMethod = "GET"
            r.setValue("Bearer \(try need(key))", forHTTPHeaderField: "Authorization")
            r.setValue("application/json", forHTTPHeaderField: "Accept")
            return r
        }

        switch provider {
        case .deepseek:
            return try bearer("https://api.deepseek.com/user/balance", key: "apiKey")
        case .xai:
            let team = try need("teamID")
            guard team.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil else {
                throw BalanceError(message: "Team ID 格式不对")
            }
            return try bearer("https://management-api.x.ai/v1/billing/teams/\(team)/prepaid/balance", key: "managementKey")
        case .minimax:
            // Balance host is api.minimaxi.com even when the profile's model endpoint is api.minimax.cn.
            var r = try bearer("https://api.minimaxi.com/account/query_balance", key: "apiKey")
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            return r
        case .glm:
            // Unofficial console endpoint (no public balance API); authenticated with the model API key.
            return try bearer("https://www.bigmodel.cn/api/biz/account/query-customer-account-report", key: "apiKey")
        case .qwen:
            let query = aliyunSignedQuery(
                accessKeyId: try need("accessKeyId"),
                accessKeySecret: try need("accessKeySecret"),
                timestamp: aliyunTimestamp(now),
                nonce: nonce
            )
            var r = URLRequest(url: URL(string: "https://business.aliyuncs.com/?\(query)")!, timeoutInterval: 15)
            r.httpMethod = "GET"
            return r
        }
    }

    /// xAI invoice preview for the current billing period (usage paid from prepaid credits).
    static func xaiPreviewRequest(credentials c: [String: String]) throws -> URLRequest {
        var r = try request(for: .xai, credentials: c)
        let url = r.url!.absoluteString.replacingOccurrences(of: "/prepaid/balance", with: "/postpaid/invoice/preview")
        r.url = URL(string: url)
        return r
    }

    // MARK: Alibaba Cloud RPC signature v1 (HMAC-SHA1)

    static func aliyunTimestamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return f.string(from: date)
    }

    static func percentEncode(_ s: String) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        return s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s
    }

    static func aliyunStringToSign(params: [String: String]) -> (canonical: String, stringToSign: String) {
        let canonical = params.keys.sorted()
            .map { "\(percentEncode($0))=\(percentEncode(params[$0]!))" }
            .joined(separator: "&")
        return (canonical, "GET&\(percentEncode("/"))&\(percentEncode(canonical))")
    }

    static func aliyunSignature(stringToSign: String, accessKeySecret: String) -> String {
        let key = SymmetricKey(data: Data((accessKeySecret + "&").utf8))
        let code = HMAC<Insecure.SHA1>.authenticationCode(for: Data(stringToSign.utf8), using: key)
        return Data(code).base64EncodedString()
    }

    static func aliyunSignedQuery(accessKeyId: String, accessKeySecret: String, timestamp: String, nonce: String) -> String {
        let params: [String: String] = [
            "Action": "QueryAccountBalance",
            "Version": "2017-12-14",
            "Format": "JSON",
            "AccessKeyId": accessKeyId,
            "SignatureMethod": "HMAC-SHA1",
            "SignatureVersion": "1.0",
            "SignatureNonce": nonce,
            "Timestamp": timestamp,
        ]
        let (canonical, toSign) = aliyunStringToSign(params: params)
        let signature = aliyunSignature(stringToSign: toSign, accessKeySecret: accessKeySecret)
        return canonical + "&Signature=" + percentEncode(signature)
    }

    // MARK: Responses

    static func parse(provider: BalanceProvider, data: Data, status: Int) throws -> BalanceResult {
        let json = try? JSONSerialization.jsonObject(with: data)
        let root = json as? [String: Any]

        if !(200..<300).contains(status) {
            throw BalanceError(message: failureMessage(status: status, root: root))
        }
        guard let root else { throw BalanceError(message: "返回内容无法解析") }

        switch provider {
        case .deepseek: return try parseDeepSeek(root)
        case .xai: throw BalanceError(message: "xAI 需要同时读取余额和用量")
        case .minimax: return try parseMiniMax(root)
        case .qwen: return try parseQwen(root)
        case .glm: return try parseGLM(root)
        }
    }

    private static func failureMessage(status: Int, root: [String: Any]?) -> String {
        switch status {
        case 401: return "密钥无效或已失效（401）"
        case 403: return "无权限（403）"
        case 429: return "请求太频繁（429）"
        default: break
        }
        var detail: String?
        if let err = root?["error"] as? [String: Any] { detail = err["message"] as? String }
        else if let err = root?["error"] as? String { detail = err }
        else if let m = root?["Message"] as? String { detail = m }
        else if let m = root?["message"] as? String { detail = m }
        if let detail, !detail.isEmpty { return "HTTP \(status)：\(String(detail.prefix(80)))" }
        return "HTTP \(status)"
    }

    /// Reads a JSON string or number as a plain decimal string.
    private static func text(_ any: Any?) -> String? {
        if let s = any as? String { return s.replacingOccurrences(of: ",", with: "") }
        if let n = any as? NSNumber { return String(format: "%.2f", n.doubleValue) }
        return nil
    }

    private static func parseDeepSeek(_ root: [String: Any]) throws -> BalanceResult {
        guard let infos = root["balance_infos"] as? [[String: Any]] else {
            throw BalanceError(message: "返回内容缺少 balance_infos")
        }
        let amounts = infos.compactMap { info -> BalanceAmount? in
            guard let total = text(info["total_balance"]) else { return nil }
            return BalanceAmount(currency: (info["currency"] as? String) ?? "", value: total)
        }
        guard !amounts.isEmpty else { throw BalanceError(message: "没有余额数据") }
        var note: String?
        if let first = infos.first {
            let granted = text(first["granted_balance"]) ?? "-"
            let topped = text(first["topped_up_balance"]) ?? "-"
            note = "充值 \(topped) · 赠送 \(granted)"
        }
        if (root["is_available"] as? Bool) == false {
            note = "余额不足，无法调用 API" + (note.map { "（\($0)）" } ?? "")
        }
        return BalanceResult(amounts: amounts, note: note)
    }

    /// xAI prepaid ledger: amounts are USD cents and inverted (a purchase is negative).
    /// `GET prepaid/balance` → `total` is the sum of top-ups only; usage comes from
    /// `GET postpaid/invoice/preview` → `coreInvoice.prepaidCreditsUsed` (also negative).
    /// Remaining = -prepaidCredits + prepaidCreditsUsed, which matches "Credits remaining" in console.x.ai.
    static func parseXAI(balance: Data, preview: Data) throws -> BalanceResult {
        guard let b = (try? JSONSerialization.jsonObject(with: balance)) as? [String: Any],
              let p = (try? JSONSerialization.jsonObject(with: preview)) as? [String: Any] else {
            throw BalanceError(message: "返回内容无法解析")
        }
        func cents(_ any: Any?) -> Decimal? {
            guard let raw = text(any) else { return nil }
            return Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX"))
        }
        let balanceTotal = cents((b["total"] as? [String: Any])?["val"])
        guard let core = p["coreInvoice"] as? [String: Any],
              let prepaid = cents((core["prepaidCredits"] as? [String: Any])?["val"]) ?? balanceTotal else {
            throw BalanceError(message: "返回内容缺少 prepaidCredits")
        }
        guard let used = cents((core["prepaidCreditsUsed"] as? [String: Any])?["val"]) else {
            throw BalanceError(message: "返回内容缺少 prepaidCreditsUsed")
        }

        let purchasedUSD = -prepaid / 100
        let usedUSD = -used / 100
        let remainingUSD = (-prepaid + used) / 100

        var note = "剩余额度 · 充值总额 $\(usd(purchasedUSD)) · 本月已用 $\(usd(usedUSD))"
        if let cycle = p["billingCycle"] as? [String: Any], let y = cycle["year"], let m = cycle["month"] {
            note += "（\(y)年\(m)月）"
        }
        return BalanceResult(amounts: [BalanceAmount(currency: "USD", value: usd(remainingUSD))], note: note)
    }

    private static func usd(_ d: Decimal) -> String {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.numberStyle = .decimal
        f.minimumFractionDigits = 2
        f.maximumFractionDigits = 2
        f.usesGroupingSeparator = false
        f.roundingMode = .halfUp
        return f.string(from: d as NSDecimalNumber) ?? "\(d)"
    }

    /// MiniMax (mainland): amounts are decimal strings in CNY; `base_resp.status_code` 0 = success
    /// (e.g. 1004 = invalid key), and errors can come back with HTTP 200.
    private static func parseMiniMax(_ root: [String: Any]) throws -> BalanceResult {
        if let base = root["base_resp"] as? [String: Any], let code = base["status_code"] as? Int, code != 0 {
            let msg = (base["status_msg"] as? String) ?? "查询失败"
            throw BalanceError(message: "\(String(msg.prefix(80)))（\(code)）")
        }
        guard let available = text(root["available_amount"]) else {
            throw BalanceError(message: "返回内容缺少 available_amount")
        }
        var parts: [String] = []
        if let v = text(root["cash_balance"]) { parts.append("现金 \(v)") }
        if let v = text(root["voucher_balance"]) { parts.append("代金券 \(v)") }
        if let v = text(root["credit_balance"]) { parts.append("授信 \(v)") }
        if let v = text(root["owed_amount"]) { parts.append("欠费 \(v)") }
        return BalanceResult(
            amounts: [BalanceAmount(currency: (root["currency"] as? String) ?? "CNY", value: available)],
            note: parts.isEmpty ? nil : parts.joined(separator: " · ")
        )
    }

    private static func parseQwen(_ root: [String: Any]) throws -> BalanceResult {
        if (root["Success"] as? Bool) == false || (root["Code"] as? String).map({ $0 != "200" }) == true {
            let code = (root["Code"] as? String) ?? ""
            let msg = (root["Message"] as? String) ?? "查询失败"
            throw BalanceError(message: code.isEmpty ? msg : "\(code)：\(String(msg.prefix(80)))")
        }
        guard let data = root["Data"] as? [String: Any], let available = text(data["AvailableAmount"]) else {
            throw BalanceError(message: "返回内容缺少 AvailableAmount")
        }
        var parts: [String] = []
        if let v = text(data["AvailableCashAmount"]) { parts.append("现金 \(v)") }
        if let v = text(data["CreditAmount"]), v != "0.00" { parts.append("信控 \(v)") }
        return BalanceResult(
            amounts: [BalanceAmount(currency: (data["Currency"] as? String) ?? "CNY", value: available)],
            note: parts.isEmpty ? "可用额度" : "可用额度 · " + parts.joined(separator: " · ")
        )
    }

    private static func parseGLM(_ root: [String: Any]) throws -> BalanceResult {
        let ok = (root["success"] as? Bool) == true && (root["code"] as? Int) == 200
        guard ok else {
            let msg = (root["msg"] as? String) ?? "查询失败"
            throw BalanceError(message: String(msg.prefix(80)))
        }
        guard let data = root["data"] as? [String: Any],
              let available = text(data["availableBalance"]) ?? text(data["balance"]) else {
            throw BalanceError(message: "返回内容缺少 availableBalance")
        }
        var parts: [String] = []
        if let v = text(data["rechargeAmount"]) { parts.append("充值 \(v)") }
        if let v = text(data["giveAmount"]) { parts.append("赠送 \(v)") }
        return BalanceResult(
            amounts: [BalanceAmount(currency: "CNY", value: available)],
            note: "现金余额（非官方接口）" + (parts.isEmpty ? "" : " · " + parts.joined(separator: " · "))
        )
    }

    // MARK: Network

    /// Runs the request(s) for one vendor and parses the answer. Never logs credentials.
    static func fetch(
        provider: BalanceProvider,
        credentials: [String: String],
        session: URLSession
    ) async throws -> BalanceResult {
        let req = try request(for: provider, credentials: credentials)
        if provider == .xai {
            let previewReq = try xaiPreviewRequest(credentials: credentials)
            let (balanceData, balanceStatus) = try await send(req, session: session)
            guard (200..<300).contains(balanceStatus) else {
                throw BalanceError(message: failureMessage(status: balanceStatus, root: nil))
            }
            let (previewData, previewStatus) = try await send(previewReq, session: session)
            guard (200..<300).contains(previewStatus) else {
                throw BalanceError(message: failureMessage(status: previewStatus, root: nil))
            }
            return try parseXAI(balance: balanceData, preview: previewData)
        }
        let (data, status) = try await send(req, session: session)
        return try parse(provider: provider, data: data, status: status)
    }

    private static func send(_ req: URLRequest, session: URLSession) async throws -> (Data, Int) {
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { throw BalanceError(message: "没有收到响应") }
            return (data, http.statusCode)
        } catch let e as BalanceError {
            throw e
        } catch {
            throw BalanceError(message: describe(networkError: error))
        }
    }

    static func describe(networkError error: Error) -> String {
        switch (error as? URLError)?.code {
        case .some(.notConnectedToInternet): return "网络未连接"
        case .some(.timedOut): return "请求超时"
        case .some(.cannotFindHost), .some(.cannotConnectToHost), .some(.networkConnectionLost):
            return "无法连接服务器"
        default: return "网络错误"
        }
    }

    /// Session without cookies / cache so balance calls never leave traces.
    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.httpCookieStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config)
    }
}

/// Extra balance-query secrets (千问 AccessKey, xAI Management Key). Kept in the Keychain under a service of
/// their own, one item per profile and field: account = "<profile UUID>.<field>". The model API key itself stays
/// in `KeychainStore` and is reused for DeepSeek / MiniMax / GLM.
enum BalanceCredentialStore {
    static var service = "com.harnessstudio.app.balance"

    enum Field: String, CaseIterable {
        case accessKeyId, accessKeySecret, managementKey
    }

    private static func account(_ profileID: UUID, _ field: Field) -> String { "\(profileID.uuidString).\(field.rawValue)" }

    @discardableResult
    static func save(_ secret: String, profileID: UUID, field: Field) -> Bool {
        let acct = account(profileID, field)
        delete(account: acct)
        let value = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return true }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: acct,
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func load(profileID: UUID, field: Field) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(profileID, field),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let s = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @discardableResult
    private static func delete(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let s = SecItemDelete(query as CFDictionary)
        return s == errSecSuccess || s == errSecItemNotFound
    }

    /// Removes every balance secret of a profile (called when the profile is deleted).
    static func deleteAll(profileID: UUID) {
        for f in Field.allCases { delete(account: account(profileID, f)) }
    }

    /// Collects what the vendor needs for this profile. nil = something is missing (shown as 未配置).
    /// DeepSeek / MiniMax / GLM use `modelKey` (the profile's own API key).
    static func credentials(for provider: BalanceProvider, profile: ProviderProfile, modelKey: String?) -> [String: String]? {
        switch provider {
        case .deepseek, .minimax, .glm:
            guard let k = modelKey?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty else { return nil }
            return ["apiKey": k]
        case .qwen:
            guard let id = load(profileID: profile.id, field: .accessKeyId),
                  let secret = load(profileID: profile.id, field: .accessKeySecret) else { return nil }
            return ["accessKeyId": id, "accessKeySecret": secret]
        case .xai:
            guard let key = load(profileID: profile.id, field: .managementKey),
                  let team = profile.balanceTeamID?.trimmingCharacters(in: .whitespacesAndNewlines), !team.isEmpty else { return nil }
            return ["managementKey": key, "teamID": team]
        }
    }
}
