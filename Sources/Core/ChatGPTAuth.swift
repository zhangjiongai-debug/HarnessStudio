import CryptoKit
import Foundation
import Network
import Security

/// "Sign in with ChatGPT" for open-source / locally run apps (ChatGPT plan usage).
/// Docs: https://developers.openai.com/siwc/token-sharing-open-source
/// Dynamic registration: the first sign-in uses client_id=dynamic_agent_client and OpenAI issues a per-user client_id.
/// Tokens are never logged; they live only in the Keychain.
enum ChatGPTOAuth {
    static let issuer = "https://auth.openai.com"
    static let authorizeEndpoint = URL(string: "https://auth.openai.com/api/accounts/authorize")!
    static let tokenEndpoint = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    static let discoveryURL = URL(string: "https://auth.openai.com/.well-known/openid-configuration")!
    static let fallbackJWKSURL = URL(string: "https://auth.openai.com/.well-known/jwks.json")!
    static let resource = "https://api.openai.com/v1"
    static let apiBase = "https://api.openai.com/v1"
    static let registrationClientID = "dynamic_agent_client"
    static let agentName = "HarnessStudio"
    static let planScope = "chatgpt.tokens.use.direct"
    static let scopes = ["openid", "profile", "email", "offline_access", "resource.invoke", planScope]
    static let callbackPath = "/auth/callback"
    static let preferredPort: UInt16 = 1455
    static let usageSettingsURL = URL(string: "https://chatgpt.com/#settings")!
    /// Function tools are grouped in one namespace (ChatGPT plan usage preview requirement).
    static let toolNamespace = "harness"

    // MARK: PKCE / random

    struct PKCE: Equatable {
        let verifier: String
        let challenge: String
        static func generate() -> PKCE {
            let v = ChatGPTOAuth.randomURLSafe(bytes: 32)
            return PKCE(verifier: v, challenge: challenge(for: v))
        }
        static func challenge(for verifier: String) -> String {
            ChatGPTOAuth.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        }
    }

    static func randomURLSafe(bytes: Int = 32) -> String {
        var b = [UInt8](repeating: 0, count: bytes)
        if SecRandomCopyBytes(kSecRandomDefault, bytes, &b) != errSecSuccess {
            for i in 0..<bytes { b[i] = UInt8.random(in: 0...255) }
        }
        return base64URL(Data(b))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecode(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }

    // MARK: Authorization URL

    struct AuthorizationRequest {
        /// nil = first-time dynamic registration.
        var issuedClientID: String?
        var hostID: String
        var redirectURI: String
        var state: String
        var nonce: String
        var pkce: PKCE
        var idTokenHint: String? = nil
        var loginHint: String? = nil
        var forceConsent: Bool = false
    }

    static func authorizeURL(_ r: AuthorizationRequest) -> URL {
        var items: [URLQueryItem] = []
        if let id = r.issuedClientID, !id.isEmpty {
            items.append(URLQueryItem(name: "client_id", value: id))
        } else {
            items.append(URLQueryItem(name: "client_id", value: registrationClientID))
            items.append(URLQueryItem(name: "agent_name_hint", value: agentName))
        }
        items.append(URLQueryItem(name: "ext_agent_host_id", value: r.hostID))
        if r.issuedClientID != nil {
            if let h = r.idTokenHint, !h.isEmpty { items.append(URLQueryItem(name: "id_token_hint", value: h)) }
            if let l = r.loginHint, !l.isEmpty { items.append(URLQueryItem(name: "login_hint", value: l)) }
        }
        items += [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: r.redirectURI),
            URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
            URLQueryItem(name: "resource", value: resource),
            URLQueryItem(name: "state", value: r.state),
            URLQueryItem(name: "nonce", value: r.nonce),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: r.pkce.challenge),
        ]
        if r.forceConsent { items.append(URLQueryItem(name: "prompt", value: "consent")) }
        let q = items.map { "\($0.name)=\(formEncode($0.value ?? ""))" }.joined(separator: "&")
        return URL(string: authorizeEndpoint.absoluteString + "?" + q)!
    }

    static func formEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    // MARK: Callback

    struct CallbackResult: Equatable {
        var code: String?
        var state: String?
        var clientID: String?
        var scope: String?
        var error: String?
        var errorDescription: String?
    }

    static func parseCallback(_ url: URL) -> CallbackResult {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func v(_ n: String) -> String? { items.first { $0.name == n }?.value.flatMap { $0.isEmpty ? nil : $0 } }
        return CallbackResult(code: v("code"), state: v("state"), clientID: v("client_id"), scope: v("scope"),
                              error: v("error"), errorDescription: v("error_description"))
    }

    // MARK: Token endpoint

    static func formRequest(_ url: URL, _ form: [(String, String)]) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = Data(form.map { "\($0.0)=\(formEncode($0.1))" }.joined(separator: "&").utf8)
        return req
    }

    static func codeExchangeRequest(clientID: String, code: String, verifier: String, redirectURI: String) -> URLRequest {
        formRequest(tokenEndpoint, [
            ("grant_type", "authorization_code"), ("client_id", clientID), ("code", code),
            ("code_verifier", verifier), ("redirect_uri", redirectURI), ("resource", resource),
        ])
    }

    static func refreshRequest(clientID: String, refreshToken: String) -> URLRequest {
        formRequest(tokenEndpoint, [
            ("grant_type", "refresh_token"), ("client_id", clientID),
            ("refresh_token", refreshToken), ("resource", resource),
        ])
    }

    static func revokeRequest(endpoint: URL, clientID: String, refreshToken: String) -> URLRequest {
        formRequest(endpoint, [("token", refreshToken), ("token_type_hint", "refresh_token"), ("client_id", clientID)])
    }

    struct TokenResponse: Equatable {
        var accessToken: String
        var refreshToken: String?
        var idToken: String?
        var expiresIn: Int
        var scopes: [String]?
    }

    /// Parses a token-endpoint response. Error bodies are reduced to their OAuth code (never echo tokens).
    static func parseTokenResponse(data: Data, status: Int) throws -> TokenResponse {
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(status), let obj, let access = obj["access_token"] as? String, !access.isEmpty else {
            let code = (obj?["error"] as? String) ?? ((obj?["error"] as? [String: Any])?["code"] as? String)
            let desc = (obj?["error_description"] as? String) ?? ((obj?["error"] as? [String: Any])?["message"] as? String) ?? (obj?["detail"] as? String) ?? ""
            throw ChatGPTAuthError.tokenEndpoint(status: status, code: code, message: String(desc.prefix(200)))
        }
        let expires = (obj["expires_in"] as? NSNumber)?.intValue ?? Int(obj["expires_in"] as? String ?? "") ?? 3600
        let scopes = (obj["scope"] as? String).map { $0.split(separator: " ").map(String.init) }
        return TokenResponse(accessToken: access, refreshToken: obj["refresh_token"] as? String,
                             idToken: obj["id_token"] as? String, expiresIn: expires, scopes: scopes)
    }

    static let terminalRefreshCodes: Set<String> = [
        "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
        "refresh_token_invalidated", "refresh_token_reused",
    ]

    // MARK: ID token

    static func decodeJWT(_ jwt: String) -> (header: [String: Any], claims: [String: Any], signingInput: Data, signature: Data)? {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              let h = base64URLDecode(parts[0]), let c = base64URLDecode(parts[1]), let s = base64URLDecode(parts[2]),
              let header = (try? JSONSerialization.jsonObject(with: h)) as? [String: Any],
              let claims = (try? JSONSerialization.jsonObject(with: c)) as? [String: Any] else { return nil }
        return (header, claims, Data("\(parts[0]).\(parts[1])".utf8), s)
    }

    struct Identity: Equatable { var subject: String; var email: String? }

    static func validateClaims(_ claims: [String: Any], clientID: String, nonce: String?, now: Date = Date()) throws -> Identity {
        guard (claims["iss"] as? String) == issuer else { throw ChatGPTAuthError.invalidIDToken("签发方不符") }
        let aud: [String] = (claims["aud"] as? [String]) ?? ((claims["aud"] as? String).map { [$0] } ?? [])
        guard aud.contains(clientID) else { throw ChatGPTAuthError.invalidIDToken("受众（client_id）不符") }
        guard let exp = (claims["exp"] as? NSNumber)?.doubleValue, exp > now.timeIntervalSince1970 - 60 else {
            throw ChatGPTAuthError.invalidIDToken("已过期")
        }
        if let nonce { guard (claims["nonce"] as? String) == nonce else { throw ChatGPTAuthError.invalidIDToken("nonce 不符") } }
        guard let sub = claims["sub"] as? String, !sub.isEmpty else { throw ChatGPTAuthError.invalidIDToken("缺少 sub") }
        return Identity(subject: sub, email: claims["email"] as? String)
    }

    /// Verifies an RS256 JWT signature against a JWKS document.
    static func verifySignature(jwt: String, jwks: Data) throws {
        guard let parsed = decodeJWT(jwt) else { throw ChatGPTAuthError.invalidIDToken("格式无效") }
        guard (parsed.header["alg"] as? String) == "RS256" else { throw ChatGPTAuthError.invalidIDToken("不支持的签名算法") }
        let kid = parsed.header["kid"] as? String
        guard let root = (try? JSONSerialization.jsonObject(with: jwks)) as? [String: Any],
              let keys = root["keys"] as? [[String: Any]] else { throw ChatGPTAuthError.invalidIDToken("无法读取签名公钥") }
        let candidates = keys.filter { ($0["kty"] as? String) == "RSA" && (kid == nil || ($0["kid"] as? String) == kid) }
        for k in candidates {
            guard let n = (k["n"] as? String).flatMap(base64URLDecode), let e = (k["e"] as? String).flatMap(base64URLDecode) else { continue }
            let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
            guard let key = SecKeyCreateWithData(rsaPublicKeyDER(modulus: n, exponent: e) as CFData, attrs as CFDictionary, nil) else { continue }
            if SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, parsed.signingInput as CFData, parsed.signature as CFData, nil) {
                return
            }
        }
        throw ChatGPTAuthError.invalidIDToken("签名校验失败")
    }

    /// PKCS#1 RSAPublicKey DER: SEQUENCE { INTEGER n, INTEGER e }.
    static func rsaPublicKeyDER(modulus: Data, exponent: Data) -> Data {
        func len(_ n: Int) -> [UInt8] {
            if n < 0x80 { return [UInt8(n)] }
            var bytes: [UInt8] = []
            var v = n
            while v > 0 { bytes.insert(UInt8(v & 0xff), at: 0); v >>= 8 }
            return [0x80 | UInt8(bytes.count)] + bytes
        }
        func integer(_ d: Data) -> [UInt8] {
            var b = [UInt8](d)
            while b.count > 1 && b[0] == 0 { b.removeFirst() }
            if let f = b.first, f & 0x80 != 0 { b.insert(0, at: 0) }
            return [0x02] + len(b.count) + b
        }
        let body = integer(modulus) + integer(exponent)
        return Data([0x30] + len(body.count) + body)
    }

    // MARK: Models

    /// GET /v1/models for a ChatGPT-plan token returns { "models": [{ slug, display_name, visibility }] }.
    static func parseModelList(_ data: Data) throws -> [CatalogModel] {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ProviderError.decoding("响应不是有效的 JSON")
        }
        if let models = obj["models"] as? [[String: Any]] {
            return ModelCatalog.dedupe(models.compactMap { m in
                if let vis = m["visibility"] as? String, vis != "list" { return nil }
                guard let slug = (m["slug"] as? String) ?? (m["id"] as? String) else { return nil }
                return CatalogModel(id: slug, displayName: m["display_name"] as? String)
            })
        }
        return try ModelCatalog.parseList(data).models
    }

    // MARK: Errors

    /// Chinese explanation for ChatGPT-plan specific failures. retry = worth a bounded backoff retry.
    static func planErrorHint(_ text: String) -> (message: String, retry: Bool)? {
        let t = text.lowercased()
        if t.contains("subscription_sharing_usage_limit_exceeded") {
            return ("ChatGPT 套餐额度已用完（或达到该应用的用量上限）。可在 ChatGPT 设置 → 用量 中查看和调整。", false)
        }
        if t.contains("subscription_sharing_user_not_eligible") {
            return ("当前 ChatGPT 账号或工作区不能把套餐额度用于此应用（需要 Plus 或 Pro）。", false)
        }
        if t.contains("subscription_sharing_unsupported_capability") {
            return ("ChatGPT 套餐模式不支持本次请求中的某项参数或工具：\(text.prefix(300))", false)
        }
        if t.contains("subscription_sharing_route_not_supported") {
            return ("ChatGPT 套餐模式不支持该接口。", false)
        }
        if t.contains("subscription_sharing_invalid_user") || t.contains("chatpass_v2_") {
            return ("ChatGPT 登录凭证未被接受，请在 设置 → 模型 中重新登录 ChatGPT。", false)
        }
        if t.contains("subscription_sharing_usage_unavailable") || t.contains("subscription_sharing_user_unavailable") {
            return ("ChatGPT 暂时无法确认用量，稍后会自动重试。", true)
        }
        return nil
    }
}

enum ChatGPTAuthError: Error, LocalizedError, Equatable {
    case notSignedIn
    case planUsageNotGranted
    case cancelled
    case timedOut
    case denied
    case stateMismatch
    case missingClientID
    case clientIDMismatch
    case accountMismatch
    case listener(String)
    case oauth(String)
    case tokenEndpoint(status: Int, code: String?, message: String)
    case invalidIDToken(String)
    case reauthRequired

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return "还没有登录 ChatGPT。请在 设置 → 模型 中点「使用 ChatGPT 登录」。"
        case .planUsageNotGranted: return "已登录 ChatGPT，但没有授权使用 ChatGPT 套餐额度。请在 设置 → 模型 中点「重新授权」。"
        case .cancelled: return "已取消登录"
        case .timedOut: return "等待浏览器授权超时，请重试"
        case .denied: return "你在浏览器中拒绝了授权"
        case .stateMismatch: return "授权回调校验失败（state 不符），请重试"
        case .missingClientID: return "注册未完成：回调中没有返回 client_id，请重试"
        case .clientIDMismatch: return "授权回调返回的 client_id 与已保存的不一致，已拒绝"
        case .accountMismatch: return "浏览器中登录的账号与这个配置已绑定的 ChatGPT 账号不同"
        case .listener(let s): return "无法启动本地回调监听：\(s)"
        case .oauth(let s): return "授权失败：\(s)"
        case .tokenEndpoint(let status, let code, let message):
            return "获取令牌失败（HTTP \(status)\(code.map { "，\($0)" } ?? "")）\(message.isEmpty ? "" : "：\(message)")"
        case .invalidIDToken(let s): return "身份令牌校验失败：\(s)"
        case .reauthRequired: return "ChatGPT 登录已失效，请在 设置 → 模型 中重新登录。"
        }
    }
}

/// One saved ChatGPT connection (secret; stored as JSON in the Keychain).
struct ChatGPTCredential: Codable, Equatable, Sendable {
    var email: String?
    var subject: String
    var clientID: String
    var idToken: String
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date
    var scopes: [String]
    var savedAt: Date

    var planUsageEnabled: Bool { scopes.contains(ChatGPTOAuth.planScope) }
    var hasUsableTokens: Bool { !accessToken.isEmpty || (refreshToken?.isEmpty == false) }
    func needsRefresh(now: Date = Date(), margin: TimeInterval = 300) -> Bool { expiresAt.timeIntervalSince(now) < margin }
}

/// Issued client mapping, kept after sign-out so the next sign-in reuses the registration.
struct ChatGPTRegistration: Codable, Equatable, Sendable {
    var clientID: String
    var email: String?
    var subject: String?
}

protocol ChatGPTCredentialStoring: AnyObject {
    func loadCredential(_ profileID: UUID) -> ChatGPTCredential?
    func saveCredential(_ c: ChatGPTCredential, profileID: UUID)
    func deleteCredential(_ profileID: UUID)
    func loadRegistration(_ profileID: UUID) -> ChatGPTRegistration?
    func saveRegistration(_ r: ChatGPTRegistration, profileID: UUID)
    func deleteRegistration(_ profileID: UUID)
}

final class KeychainChatGPTStore: ChatGPTCredentialStoring {
    private func tokensAccount(_ id: UUID) -> String { "chatgpt.tokens.\(id.uuidString)" }
    private func regAccount(_ id: UUID) -> String { "chatgpt.registration.\(id.uuidString)" }
    private func load<T: Decodable>(_ account: String) -> T? {
        guard let s = KeychainStore.load(account: account) else { return nil }
        let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970
        return try? d.decode(T.self, from: Data(s.utf8))
    }
    private func save<T: Encodable>(_ v: T, _ account: String) {
        let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970
        guard let data = try? e.encode(v), let s = String(data: data, encoding: .utf8) else { return }
        KeychainStore.save(s, account: account)
    }
    func loadCredential(_ id: UUID) -> ChatGPTCredential? { load(tokensAccount(id)) }
    func saveCredential(_ c: ChatGPTCredential, profileID id: UUID) { save(c, tokensAccount(id)) }
    func deleteCredential(_ id: UUID) { KeychainStore.delete(account: tokensAccount(id)) }
    func loadRegistration(_ id: UUID) -> ChatGPTRegistration? { load(regAccount(id)) }
    func saveRegistration(_ r: ChatGPTRegistration, profileID id: UUID) { save(r, regAccount(id)) }
    func deleteRegistration(_ id: UUID) { KeychainStore.delete(account: regAccount(id)) }
}

final class InMemoryChatGPTStore: ChatGPTCredentialStoring {
    var credentials: [UUID: ChatGPTCredential] = [:]
    var registrations: [UUID: ChatGPTRegistration] = [:]
    func loadCredential(_ id: UUID) -> ChatGPTCredential? { credentials[id] }
    func saveCredential(_ c: ChatGPTCredential, profileID id: UUID) { credentials[id] = c }
    func deleteCredential(_ id: UUID) { credentials[id] = nil }
    func loadRegistration(_ id: UUID) -> ChatGPTRegistration? { registrations[id] }
    func saveRegistration(_ r: ChatGPTRegistration, profileID id: UUID) { registrations[id] = r }
    func deleteRegistration(_ id: UUID) { registrations[id] = nil }
}

/// Stable, opaque per-installation host id (urn:uuid:...), created once before the first sign-in.
enum ChatGPTHostID {
    static let defaultsKey = "chatgpt.extAgentHostID"
    static func current(_ defaults: UserDefaults = .standard) -> String {
        if let s = defaults.string(forKey: defaultsKey), s.hasPrefix("urn:uuid:") { return s }
        let s = "urn:uuid:" + UUID().uuidString.lowercased()
        defaults.set(s, forKey: defaultsKey)
        return s
    }
}

/// Minimal HTTP listener on 127.0.0.1 that captures the OAuth redirect.
final class ChatGPTLoopbackServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.harnessstudio.chatgpt.loopback")
    private let lock = NSLock()
    private var listener: NWListener?
    private var waiter: CheckedContinuation<URL, Error>?
    private var result: Result<URL, Error>?
    private(set) var port: UInt16 = 0

    var redirectURI: String { "http://127.0.0.1:\(port)\(ChatGPTOAuth.callbackPath)" }

    /// Tries each port in order (0 = any free port) and returns once the listener is ready.
    func start(ports: [UInt16] = [ChatGPTOAuth.preferredPort, 0]) async throws {
        var lastError = "未知错误"
        for p in ports {
            do {
                port = try await startListener(port: p)
                return
            } catch {
                lastError = error.localizedDescription
            }
        }
        throw ChatGPTAuthError.listener(lastError)
    }

    private func startListener(port p: UInt16) async throws -> UInt16 {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: p) ?? .any)
        let l = try NWListener(using: params)
        l.newConnectionHandler = { [weak self] c in self?.handle(c) }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            var resumed = false
            l.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if !resumed {
                        resumed = true
                        self?.lock.lock(); self?.listener = l; self?.lock.unlock()
                        cont.resume(returning: l.port?.rawValue ?? p)
                    }
                case .failed(let e), .waiting(let e):
                    l.cancel()
                    if !resumed { resumed = true; cont.resume(throwing: e) }
                case .cancelled:
                    if !resumed { resumed = true; cont.resume(throwing: ChatGPTAuthError.cancelled) }
                default: break
                }
            }
            l.start(queue: queue)
        }
    }

    func waitForCallback(timeout: TimeInterval = 300) async throws -> URL {
        let timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            if !Task.isCancelled { self?.finish(.failure(ChatGPTAuthError.timedOut)) }
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
                lock.lock()
                if let r = result { lock.unlock(); cont.resume(with: r); return }
                waiter = cont
                lock.unlock()
            }
        } onCancel: { [weak self] in
            self?.finish(.failure(ChatGPTAuthError.cancelled))
        }
    }

    func cancel() { finish(.failure(ChatGPTAuthError.cancelled)) }

    func stop() {
        lock.lock(); let l = listener; listener = nil; lock.unlock()
        l?.cancel()
    }

    private func finish(_ r: Result<URL, Error>) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = r
        let w = waiter; waiter = nil
        lock.unlock()
        w?.resume(with: r)
    }

    private func handle(_ c: NWConnection) {
        c.start(queue: queue)
        receive(c, buffer: Data())
    }

    private func receive(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { c.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if buf.range(of: Data("\r\n\r\n".utf8)) == nil && !isComplete && error == nil && buf.count < 65_536 {
                self.receive(c, buffer: buf); return
            }
            let firstLine = String(decoding: buf.prefix(8192), as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let target = parts.count >= 2 ? String(parts[1]) : ""
            let url = URL(string: "http://127.0.0.1:\(self.port)\(target)")
            if let url, url.path == ChatGPTOAuth.callbackPath {
                let cb = ChatGPTOAuth.parseCallback(url)
                let ok = cb.error == nil && cb.code != nil
                self.respond(c, status: "200 OK", html: Self.page(ok: ok))
                self.finish(.success(url))
            } else {
                self.respond(c, status: "404 Not Found", html: "<html><body>Not found</body></html>")
            }
        }
    }

    private func respond(_ c: NWConnection, status: String, html: String) {
        let body = Data(html.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
        c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
    }

    static func page(ok: Bool) -> String {
        let title = ok ? "已完成授权" : "授权未完成"
        let msg = ok ? "可以关闭这个页面，回到 HarnessStudio。" : "请回到 HarnessStudio 查看原因后重试。"
        return "<!doctype html><html lang=\"zh-CN\"><head><meta charset=\"utf-8\"><title>HarnessStudio · \(title)</title></head><body style=\"font-family:-apple-system,sans-serif;text-align:center;padding-top:80px\"><h2>\(title)</h2><p>\(msg)</p></body></html>"
    }
}

/// Owns the sign-in flow, token refresh and sign-out for ChatGPT-login profiles.
@MainActor
final class ChatGPTAuthManager {
    static let shared = ChatGPTAuthManager()

    var session: URLSession = .shared
    var store: ChatGPTCredentialStoring = KeychainChatGPTStore()
    var hostID: () -> String = { ChatGPTHostID.current() }
    var callbackTimeout: TimeInterval = 300
    var callbackPorts: [UInt16] = [ChatGPTOAuth.preferredPort, 0]
    var now: () -> Date = { Date() }

    private var refreshTasks: [UUID: Task<ChatGPTCredential, Error>] = [:]
    private var activeServer: ChatGPTLoopbackServer?
    private var jwksCache: Data?

    func credential(for profileID: UUID) -> ChatGPTCredential? { store.loadCredential(profileID) }
    func registration(for profileID: UUID) -> ChatGPTRegistration? { store.loadRegistration(profileID) }
    func isSignedIn(_ profileID: UUID) -> Bool { store.loadCredential(profileID)?.hasUsableTokens == true }
    var isSigningIn: Bool { activeServer != nil }

    func cancelSignIn() { activeServer?.cancel() }

    /// Runs the browser flow: loopback listener + PKCE/state/nonce, then code exchange and ID-token validation.
    @discardableResult
    func signIn(profileID: UUID, forceConsent: Bool = false, open: (URL) -> Void) async throws -> ChatGPTCredential {
        activeServer?.cancel()
        let server = ChatGPTLoopbackServer()
        activeServer = server
        defer { server.stop(); if activeServer === server { activeServer = nil } }
        try await server.start(ports: callbackPorts)

        let reg = store.loadRegistration(profileID)
        let previous = store.loadCredential(profileID)
        let state = ChatGPTOAuth.randomURLSafe()
        let nonce = ChatGPTOAuth.randomURLSafe()
        let pkce = ChatGPTOAuth.PKCE.generate()
        let redirectURI = server.redirectURI
        let hint = previous?.idToken.isEmpty == false ? previous?.idToken : nil
        let url = ChatGPTOAuth.authorizeURL(.init(
            issuedClientID: reg?.clientID, hostID: hostID(), redirectURI: redirectURI,
            state: state, nonce: nonce, pkce: pkce,
            idTokenHint: hint, loginHint: previous?.email ?? reg?.email, forceConsent: forceConsent))
        open(url)

        let callbackURL = try await server.waitForCallback(timeout: callbackTimeout)
        let cb = ChatGPTOAuth.parseCallback(callbackURL)
        guard cb.state == state else { throw ChatGPTAuthError.stateMismatch }
        if let err = cb.error {
            if err == "access_denied" { throw ChatGPTAuthError.denied }
            throw ChatGPTAuthError.oauth(cb.errorDescription.map { "\(err)：\($0)" } ?? err)
        }
        guard let code = cb.code else { throw ChatGPTAuthError.oauth("回调中没有授权码") }

        let clientID: String
        if let saved = reg?.clientID {
            if let returned = cb.clientID, returned != saved { throw ChatGPTAuthError.clientIDMismatch }
            clientID = saved
        } else {
            guard let issued = cb.clientID, issued != ChatGPTOAuth.registrationClientID else { throw ChatGPTAuthError.missingClientID }
            clientID = issued
            // Keep the issued client even if the code exchange fails, so a retry does not register again.
            store.saveRegistration(ChatGPTRegistration(clientID: issued, email: nil, subject: nil), profileID: profileID)
        }

        let (data, resp) = try await session.data(for: ChatGPTOAuth.codeExchangeRequest(
            clientID: clientID, code: code, verifier: pkce.verifier, redirectURI: redirectURI))
        let tokens = try ChatGPTOAuth.parseTokenResponse(data: data, status: (resp as? HTTPURLResponse)?.statusCode ?? 0)
        guard let idToken = tokens.idToken else { throw ChatGPTAuthError.invalidIDToken("没有返回身份令牌") }
        try await verifyIDTokenSignature(idToken)
        guard let parsed = ChatGPTOAuth.decodeJWT(idToken) else { throw ChatGPTAuthError.invalidIDToken("格式无效") }
        let identity = try ChatGPTOAuth.validateClaims(parsed.claims, clientID: clientID, nonce: nonce, now: now())
        if let known = reg?.subject, known != identity.subject { throw ChatGPTAuthError.accountMismatch }

        let scopes = tokens.scopes ?? cb.scope.map { $0.split(whereSeparator: { $0 == " " || $0 == "+" }).map(String.init) } ?? []
        let cred = ChatGPTCredential(
            email: identity.email, subject: identity.subject, clientID: clientID, idToken: idToken,
            accessToken: tokens.accessToken, refreshToken: tokens.refreshToken,
            expiresAt: now().addingTimeInterval(TimeInterval(tokens.expiresIn)), scopes: scopes, savedAt: now())
        store.saveRegistration(ChatGPTRegistration(clientID: clientID, email: identity.email, subject: identity.subject), profileID: profileID)
        store.saveCredential(cred, profileID: profileID)
        ChatGPTQuotaStore.shared.clear(profileID)
        return cred
    }

    /// A valid access token for inference / model listing, refreshing near expiry (refreshes are serialized).
    func accessToken(for profileID: UUID, forceRefresh: Bool = false) async throws -> String {
        guard let cred = store.loadCredential(profileID), cred.hasUsableTokens else {
            if store.loadCredential(profileID) != nil { throw ChatGPTAuthError.reauthRequired }
            throw ChatGPTAuthError.notSignedIn
        }
        guard cred.planUsageEnabled else { throw ChatGPTAuthError.planUsageNotGranted }
        if !forceRefresh && !cred.accessToken.isEmpty && !cred.needsRefresh(now: now()) { return cred.accessToken }
        return try await refresh(profileID: profileID).accessToken
    }

    func refresh(profileID: UUID) async throws -> ChatGPTCredential {
        if let t = refreshTasks[profileID] { return try await t.value }
        let task = Task { @MainActor () throws -> ChatGPTCredential in
            guard let cred = self.store.loadCredential(profileID) else { throw ChatGPTAuthError.notSignedIn }
            guard let rt = cred.refreshToken, !rt.isEmpty else {
                if cred.accessToken.isEmpty || cred.needsRefresh(now: self.now(), margin: 0) { throw ChatGPTAuthError.reauthRequired }
                return cred
            }
            let (data, resp) = try await self.session.data(for: ChatGPTOAuth.refreshRequest(clientID: cred.clientID, refreshToken: rt))
            let tokens: ChatGPTOAuth.TokenResponse
            do {
                tokens = try ChatGPTOAuth.parseTokenResponse(data: data, status: (resp as? HTTPURLResponse)?.statusCode ?? 0)
            } catch ChatGPTAuthError.tokenEndpoint(let status, let code, let message) {
                if let code, ChatGPTOAuth.terminalRefreshCodes.contains(code) || code == "invalid_client" {
                    var cleared = cred
                    cleared.accessToken = ""; cleared.refreshToken = nil; cleared.expiresAt = .distantPast
                    self.store.saveCredential(cleared, profileID: profileID)
                    throw ChatGPTAuthError.reauthRequired
                }
                throw ChatGPTAuthError.tokenEndpoint(status: status, code: code, message: message)
            }
            var updated = cred
            updated.accessToken = tokens.accessToken
            if let r = tokens.refreshToken { updated.refreshToken = r }
            if let i = tokens.idToken { updated.idToken = i }
            if let s = tokens.scopes { updated.scopes = s }
            updated.expiresAt = self.now().addingTimeInterval(TimeInterval(tokens.expiresIn))
            updated.savedAt = self.now()
            self.store.saveCredential(updated, profileID: profileID)
            return updated
        }
        refreshTasks[profileID] = task
        defer { refreshTasks[profileID] = nil }
        return try await task.value
    }

    /// Revokes the refresh token (best effort, with retries) and clears tokens. Keeps the client registration.
    /// Returns whether remote revocation was confirmed.
    @discardableResult
    func signOut(profileID: UUID) async -> Bool {
        guard let cred = store.loadCredential(profileID) else { return true }
        var confirmed = cred.refreshToken == nil
        if let rt = cred.refreshToken {
            let endpoint = await revocationEndpoint()
            for attempt in 0..<3 {
                if let (_, resp) = try? await session.data(for: ChatGPTOAuth.revokeRequest(endpoint: endpoint, clientID: cred.clientID, refreshToken: rt)),
                   let status = (resp as? HTTPURLResponse)?.statusCode {
                    if status == 200 { confirmed = true; break }
                    if status < 500 { break }
                }
                try? await Task.sleep(nanoseconds: UInt64(300_000_000 * (attempt + 1)))
            }
        }
        store.deleteCredential(profileID)
        ChatGPTQuotaStore.shared.clear(profileID)
        return confirmed
    }

    /// Removes everything for a deleted profile.
    func forget(profileID: UUID) {
        store.deleteCredential(profileID)
        ChatGPTQuotaStore.shared.clear(profileID)
        store.deleteRegistration(profileID)
    }

    private func discovery() async -> [String: Any]? {
        guard let (data, _) = try? await session.data(from: ChatGPTOAuth.discoveryURL) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func revocationEndpoint() async -> URL {
        if let s = await discovery()?["revocation_endpoint"] as? String, let u = URL(string: s) { return u }
        return URL(string: "https://auth.openai.com/oauth/revoke")!
    }

    private func verifyIDTokenSignature(_ jwt: String) async throws {
        if let cached = jwksCache, (try? ChatGPTOAuth.verifySignature(jwt: jwt, jwks: cached)) != nil { return }
        var jwksURL = ChatGPTOAuth.fallbackJWKSURL
        if let s = await discovery()?["jwks_uri"] as? String, let u = URL(string: s) { jwksURL = u }
        let (data, _) = try await session.data(from: jwksURL)
        try ChatGPTOAuth.verifySignature(jwt: jwt, jwks: data)
        jwksCache = data
    }
}
