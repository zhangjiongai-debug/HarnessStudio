import Foundation

/// One entry in a provider's model list (id is what the API expects).
struct CatalogModel: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: String
    var displayName: String?

    var label: String {
        if let d = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty, d != id { return "\(d)（\(id)）" }
        return id
    }
}

struct ModelListPage: Equatable {
    var models: [CatalogModel]
    var hasMore: Bool
    var lastID: String?
}

/// Lists models from an OpenAI-compatible `GET {base}/models` or Anthropic `GET /v1/models`.
enum ModelCatalog {
    static let maxPages = 8

    static func modelsListURL(for profile: ProviderProfile, afterID: String? = nil) -> URL? {
        var base = profile.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        let path: String
        switch profile.kind {
        case .openAICompatible:
            if base.hasSuffix("/chat/completions") {
                base.removeLast("/chat/completions".count)
                while base.hasSuffix("/") { base.removeLast() }
            }
            path = base.hasSuffix("/models") ? base : base + "/models"
        case .openAIResponses, .chatGPT:
            for suffix in ["/responses", "/chat/completions"] where base.hasSuffix(suffix) {
                base.removeLast(suffix.count)
                while base.hasSuffix("/") { base.removeLast() }
            }
            if base.hasSuffix("/models") {
                path = base
            } else if let u = URL(string: base), u.host?.lowercased() == "api.openai.com", u.path.isEmpty {
                path = base + "/v1/models"
            } else {
                path = base + "/models"
            }
        case .anthropic:
            if base.hasSuffix("/messages") {
                base.removeLast("/messages".count)
                while base.hasSuffix("/") { base.removeLast() }
            }
            if base.hasSuffix("/models") { path = base }
            else if base.hasSuffix("/v1") { path = base + "/models" }
            else { path = base + "/v1/models" }
        }
        guard var comps = URLComponents(string: path) else { return nil }
        var q = comps.queryItems ?? []
        // `limit` (and `after_id`) are Anthropic /v1/models parameters. OpenAI-style endpoints reject
        // unknown query names (Google's OpenAI-compatible endpoint: 400 "Unknown name limit").
        if profile.kind == .anthropic {
            q.append(URLQueryItem(name: "limit", value: "200"))
            if let afterID, !afterID.isEmpty { q.append(URLQueryItem(name: "after_id", value: afterID)) }
        }
        comps.queryItems = q.isEmpty ? nil : q
        return comps.url
    }

    static func listRequest(profile: ProviderProfile, apiKey: String, afterID: String? = nil) throws -> URLRequest {
        guard let url = modelsListURL(for: profile, afterID: afterID) else {
            throw ProviderError.notConfigured("地址无效：\(profile.baseURL)")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        switch profile.kind {
        case .openAICompatible, .openAIResponses, .chatGPT:
            if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        case .anthropic:
            if !key.isEmpty { req.setValue(key, forHTTPHeaderField: "x-api-key") }
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }
        for (k, v) in profile.extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        return req
    }

    /// Built-in suggestions so the dropdown is useful before the first fetch.
    static func suggestedModels(for profile: ProviderProfile) -> [CatalogModel] {
        let host = hostOf(profile.baseURL)
        let ids: [String]
        switch profile.kind {
        case .openAICompatible:
            if host.contains("deepseek.com") {
                ids = ["deepseek-chat", "deepseek-reasoner"]
            } else if host.contains("dashscope.aliyuncs.com") || host.contains("aliyuncs.com") {
                ids = ["qwen-plus", "qwen-turbo", "qwen-max", "qwen-long", "qwen-plus-latest", "qwen-max-latest", "qwen-coder-plus", "qwen-vl-plus", "qwq-plus"]
            } else if host.contains("moonshot.cn") || host.contains("moonshot.ai") {
                ids = ["kimi-k2-0905-preview", "kimi-k2-turbo-preview", "kimi-latest", "moonshot-v1-8k", "moonshot-v1-32k", "moonshot-v1-128k"]
            } else if host.contains("bigmodel.cn") {
                ids = ["glm-4.6", "glm-4.5", "glm-4.5-air", "glm-4-plus", "glm-4-flash", "glm-4-air", "glm-4-airx"]
            } else if host.contains("localhost") || host.contains("127.0.0.1") {
                ids = ["qwen2.5-coder:7b", "qwen2.5:7b", "llama3.2", "deepseek-r1", "mistral", "codellama"]
            } else if host.contains("openai.com") {
                ids = ["gpt-4o-mini", "gpt-4o", "gpt-4.1", "gpt-4.1-mini", "gpt-4.1-nano", "o3", "o3-mini", "o4-mini"]
            } else {
                ids = []
            }
        case .openAIResponses:
            if host.contains("openai.com") {
                ids = ["gpt-4.1", "gpt-4.1-mini", "gpt-4.1-nano", "gpt-5", "gpt-5-mini", "gpt-5-nano", "gpt-5-codex", "o3", "o4-mini", "gpt-4o", "gpt-4o-mini"]
            } else if host.contains("localhost") || host.contains("127.0.0.1") {
                ids = ["qwen2.5-coder:7b", "qwen2.5:7b", "llama3.2", "deepseek-r1", "mistral"]
            } else {
                ids = []
            }
        case .chatGPT:
            ids = []
        case .anthropic:
            if host.contains("deepseek.com") {
                ids = ["deepseek-chat", "deepseek-reasoner"]
            } else {
                ids = ["claude-sonnet-4-5", "claude-opus-4-5", "claude-haiku-4-5", "claude-opus-5-5", "claude-sonnet-4-0", "claude-opus-4-0"]
            }
        }
        return dedupe(ids.map { CatalogModel(id: $0, displayName: nil) })
    }

    /// Fetched cache if present, otherwise the built-in suggestions.
    static func displayedModels(for profile: ProviderProfile) -> [CatalogModel] {
        if let cached = profile.cachedModels, !cached.isEmpty { return dedupe(cached) }
        return suggestedModels(for: profile)
    }

    static func parseList(_ data: Data) throws -> ModelListPage {
        guard !data.isEmpty, let json = try? JSONSerialization.jsonObject(with: data) else {
            throw ProviderError.decoding("响应不是有效的 JSON")
        }
        if let arr = json as? [Any] {
            return ModelListPage(models: dedupe(parseItems(arr)), hasMore: false, lastID: nil)
        }
        guard let obj = json as? [String: Any] else {
            throw ProviderError.decoding("响应格式无法识别")
        }
        if let err = errorMessage(obj) { throw ProviderError.api(err) }
        let items = array(in: obj, keys: ["data", "models", "result"])
        let models = dedupe(parseItems(items))
        if models.isEmpty, obj["object"] == nil, obj["data"] == nil, obj["models"] == nil {
            throw ProviderError.decoding("响应里没有 data / models 列表")
        }
        let hasMore = bool(obj["has_more"]) || bool(obj["hasMore"])
        let last = string(obj["last_id"]) ?? string(obj["lastId"]) ?? models.last?.id
        return ModelListPage(models: models, hasMore: hasMore, lastID: last)
    }

    static func fetch(profile: ProviderProfile, apiKey: String, session: URLSession = .shared) async throws -> [CatalogModel] {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = hostOf(profile.baseURL)
        let local = host.contains("localhost") || host.contains("127.0.0.1")
        if key.isEmpty && !local && profile.kind == .anthropic {
            throw ProviderError.notConfigured("还没有 API 密钥。请先填写并保存密钥，再获取模型列表。")
        }
        if key.isEmpty && profile.kind == .chatGPT {
            throw ProviderError.notConfigured("还没有登录 ChatGPT。请先点「使用 ChatGPT 登录」，再获取模型列表。")
        }
        var all: [CatalogModel] = []
        var after: String? = nil
        for _ in 0..<maxPages {
            let req = try listRequest(profile: profile, apiKey: key, afterID: after)
            let data: Data
            let resp: URLResponse
            do {
                (data, resp) = try await session.data(for: req)
            } catch {
                throw error
            }
            guard let http = resp as? HTTPURLResponse else { throw ProviderError.api("没有收到 HTTP 响应") }
            if http.statusCode >= 400 {
                throw ProviderError.http(status: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
            }
            let page = profile.kind == .chatGPT
                ? ModelListPage(models: try ChatGPTOAuth.parseModelList(data), hasMore: false, lastID: nil)
                : try parseList(data)
            all.append(contentsOf: page.models)
            if page.hasMore, let id = page.lastID, !id.isEmpty, id != after {
                after = id
                continue
            }
            break
        }
        let models = dedupe(all)
        if models.isEmpty { throw ProviderError.api("接口返回了空的模型列表") }
        return models
    }

    static func chineseMessage(for error: Error) -> String {
        if let p = error as? ProviderError {
            switch p {
            case .notConfigured(let s): return s
            case .http(let status, let body):
                let brief = briefBody(body)
                switch status {
                case 401, 403: return "密钥无效或没有权限（HTTP \(status)）。请检查已保存的 API 密钥。\(brief.isEmpty ? "" : " \(brief)")"
                case 404: return "该地址没有模型列表接口（HTTP 404）。可以手动输入模型名，或检查 Base URL。"
                case 429: return "请求过于频繁（HTTP 429），请稍后再试。"
                default: return "获取模型列表失败（HTTP \(status)）\(brief.isEmpty ? "" : "：\(brief)")"
                }
            case .api(let s): return s
            case .decoding(let s): return "无法解析模型列表：\(s)"
            case .cancelled: return "已取消"
            }
        }
        let n = error as NSError
        if n.domain == NSURLErrorDomain {
            switch n.code {
            case NSURLErrorNotConnectedToInternet: return "网络不可用，请检查网络连接。"
            case NSURLErrorTimedOut: return "连接超时，请稍后重试。"
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return "找不到服务器，请检查 Base URL。"
            case NSURLErrorCannotConnectToHost: return "无法连接到服务器，请检查 Base URL 或网络。"
            default: return "网络错误：\(n.localizedDescription)"
            }
        }
        return error.localizedDescription
    }

    // MARK: - Helpers

    static func hostOf(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") { s = "https://\(s)" }
        return URL(string: s)?.host?.lowercased() ?? s.lowercased()
    }

    static func dedupe(_ models: [CatalogModel]) -> [CatalogModel] {
        var seen = Set<String>()
        var out: [CatalogModel] = []
        for m in models {
            let id = m.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, !seen.contains(id) else { continue }
            seen.insert(id)
            var copy = m
            copy.id = id
            if let d = m.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty { copy.displayName = d }
            else { copy.displayName = nil }
            out.append(copy)
        }
        return out
    }

    private static func parseItems(_ items: [Any]) -> [CatalogModel] {
        items.compactMap { item in
            if let s = item as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : CatalogModel(id: t, displayName: nil)
            }
            guard let o = item as? [String: Any] else { return nil }
            let id = string(o["id"]) ?? string(o["name"]) ?? string(o["model"]) ?? ""
            let t = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return nil }
            let display = string(o["display_name"]) ?? string(o["displayName"])
            return CatalogModel(id: t, displayName: display)
        }
    }

    private static func array(in obj: [String: Any], keys: [String]) -> [Any] {
        for k in keys {
            if let a = obj[k] as? [Any] { return a }
            if let inner = obj[k] as? [String: Any] {
                let a = array(in: inner, keys: keys)
                if !a.isEmpty { return a }
            }
        }
        return []
    }

    private static func string(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    private static func bool(_ v: Any?) -> Bool {
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.boolValue }
        if let s = v as? String { return ["true", "1", "yes"].contains(s.lowercased()) }
        return false
    }

    private static func errorMessage(_ obj: [String: Any]) -> String? {
        if let s = obj["error"] as? String { return s }
        if let e = obj["error"] as? [String: Any], let s = string(e["message"]) ?? string(e["msg"]) { return s }
        if let s = string(obj["message"]), obj["data"] == nil, obj["models"] == nil { return s }
        return nil
    }

    private static func briefBody(_ body: String) -> String {
        let t = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return "" }
        if let data = t.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let msg = errorMessage(obj) ?? (obj["msg"] as? String) {
            return String(msg.prefix(200))
        }
        return String(t.prefix(200)).replacingOccurrences(of: "\n", with: " ")
    }
}
