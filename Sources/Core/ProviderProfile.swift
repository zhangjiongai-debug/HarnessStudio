import Foundation
import Security

enum ProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case openAICompatible
    case openAIResponses
    case anthropic
    /// "Sign in with ChatGPT": Responses API billed to the user's ChatGPT plan (OAuth, no API key).
    case chatGPT
    var id: String { rawValue }
    /// Both OpenAI Responses and ChatGPT login speak the Responses wire format.
    var usesResponsesAPI: Bool { self == .openAIResponses || self == .chatGPT }
    var displayName: String {
        switch self {
        case .openAICompatible: return "OpenAI 兼容（Chat Completions）"
        case .openAIResponses: return "OpenAI Responses"
        case .anthropic: return "Anthropic 原生（Messages）"
        case .chatGPT: return "ChatGPT 登录（使用 ChatGPT 套餐）"
        }
    }
    var shortDisplayName: String {
        switch self {
        case .openAICompatible: return "OpenAI 兼容"
        case .openAIResponses: return "OpenAI Responses"
        case .anthropic: return "Anthropic"
        case .chatGPT: return "ChatGPT 登录"
        }
    }
}

/// Thinking depth for reasoning-capable models on the OpenAI Responses API
/// (`reasoning.effort`). `nil` on the profile means "model default" (field omitted).
enum ReasoningEffort: String, Codable, CaseIterable, Identifiable, Sendable {
    case minimal, low, medium, high
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .minimal: return "最低"
        case .low: return "低"
        case .medium: return "中"
        case .high: return "高"
        }
    }
    var menuDetail: String {
        switch self {
        case .minimal: return "几乎不思考，响应最快"
        case .low: return "少量思考，速度与质量兼顾"
        case .medium: return "适中思考，日常推荐"
        case .high: return "深入思考，慢但适合复杂任务"
        }
    }
}

struct ProviderProfile: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var kind: ProviderKind
    var baseURL: String
    var model: String
    /// Per-profile output token cap. `nil` means auto: OpenAI-compatible omits `max_tokens` so the server uses
    /// the model's native default; Anthropic (where `max_tokens` is required) picks a model-appropriate default.
    var maxTokens: Int? = nil
    var temperature: Double? = nil
    var stream: Bool = true
    /// Newer OpenAI models want `max_completion_tokens` instead of `max_tokens`.
    var useMaxCompletionTokens: Bool = false
    var extraHeaders: [String: String] = [:]
    /// Whether the model takes image input. nil = guess from the model name (see `acceptsImages`).
    var supportsVision: Bool? = nil
    /// Thinking depth sent as `reasoning.effort` (Responses API only). nil = model default.
    var reasoningEffort: ReasoningEffort? = nil
    /// Last successfully fetched model list for this profile (nil = never fetched).
    var cachedModels: [CatalogModel]? = nil
    var cachedModelsAt: Date? = nil
    /// xAI Team ID used to query the account balance (not a secret; the Management Key lives in the Keychain).
    var balanceTeamID: String? = nil

    /// Stored under `maxOutputTokens` so legacy profiles (which serialized an unused `maxTokens: 8192`)
    /// seamlessly migrate to `nil` (auto / server default) on upgrade.
    private enum CodingKeys: String, CodingKey {
        case id, name, kind, baseURL, model
        case maxTokens = "maxOutputTokens"
        case temperature, stream, useMaxCompletionTokens, extraHeaders, supportsVision, reasoningEffort, cachedModels, cachedModelsAt, balanceTeamID
    }

    /// Trims the model id (and base URL) so typoed spaces don't get sent to the API.
    func normalized() -> ProviderProfile {
        var p = self
        p.model = p.model.trimmingCharacters(in: .whitespacesAndNewlines)
        p.baseURL = p.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        p.name = p.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let m = p.maxTokens, m <= 0 { p.maxTokens = nil }
        return p
    }

    /// Fallback used only for Anthropic Messages API (which requires an integer `max_tokens` field) when `maxTokens == nil`.
    static func defaultAnthropicMaxTokens(model: String) -> Int {
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["claude-3-opus", "claude-3-haiku", "claude-3-sonnet"].contains(where: { m.contains($0) }) { return 4096 }
        if m.contains("claude-3-5") || (m.contains("deepseek-chat") && !m.contains("v4")) { return 8192 }
        return 32000
    }

    /// Estimated total input context window (in tokens) inferred from the model identifier.
    static func estimatedContextWindow(model: String) -> Int {
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if m.contains("1m") || m.contains("1000k") { return 1_000_000 }
        if m.contains("256k") { return 256_000 }
        if m.contains("200k") { return 200_000 }
        if m.contains("128k") { return 128_000 }
        if m.contains("64k") { return 64_000 }
        if m.contains("32k") { return 32_000 }
        if m.contains("16k") { return 16_000 }
        if m.contains("8k") { return 8_192 }
        if m.contains("gemini") || m.contains("gpt-4.1") || m.contains("qwen-long") { return 1_000_000 }
        if m.contains("gpt-5") || m.contains("codex") { return 272_000 }
        if m.contains("kimi-k2") { return 256_000 }
        if m.contains("claude") || m.hasPrefix("o1") || m.hasPrefix("o3") || m.hasPrefix("o4")
            || m.contains("glm-4.5") || m.contains("glm-4.6") || m.contains("glm-5") {
            return 200_000
        }
        if m.contains("gpt-3.5") { return 16_000 }
        if [":7b", ":8b", "-7b", "-8b"].contains(where: { m.contains($0) }) { return 64_000 }
        return 128_000
    }

    var acceptsImages: Bool { supportsVision ?? Self.guessVision(model: model) }

    /// Models are assumed to take images unless the name matches a known text-only family.
    static func guessVision(model: String) -> Bool {
        let m = model.lowercased()
        if ["vision", "-vl"].contains(where: { m.contains($0) }) { return true }
        return !["deepseek", "gpt-3.5", "o1-mini", "o1-preview", "o3-mini"].contains { m.contains($0) }
    }

    var endpointURL: URL? {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        switch kind {
        case .openAICompatible:
            if base.hasSuffix("/chat/completions") { return URL(string: base) }
            return URL(string: base + "/chat/completions")
        case .openAIResponses, .chatGPT:
            if base.hasSuffix("/responses") { return URL(string: base) }
            if base.hasSuffix("/chat/completions") {
                base.removeLast("/chat/completions".count)
                while base.hasSuffix("/") { base.removeLast() }
            }
            if let u = URL(string: base), u.host?.lowercased() == "api.openai.com", u.path.isEmpty {
                return URL(string: base + "/v1/responses")
            }
            return URL(string: base + "/responses")
        case .anthropic:
            if base.hasSuffix("/messages") { return URL(string: base) }
            if base.hasSuffix("/v1") { return URL(string: base + "/messages") }
            return URL(string: base + "/v1/messages")
        }
    }

    static let presets: [ProviderProfile] = [
        ProviderProfile(name: "DeepSeek", kind: .openAICompatible, baseURL: "https://api.deepseek.com/v1", model: "deepseek-chat"),
        ProviderProfile(name: "通义千问", kind: .openAICompatible, baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1", model: "qwen-plus"),
        ProviderProfile(name: "Kimi", kind: .openAICompatible, baseURL: "https://api.moonshot.cn/v1", model: "kimi-k2-0905-preview"),
        ProviderProfile(name: "智谱 GLM", kind: .openAICompatible, baseURL: "https://open.bigmodel.cn/api/paas/v4", model: "glm-4.6"),
        ProviderProfile(name: "Ollama 本地", kind: .openAICompatible, baseURL: "http://localhost:11434/v1", model: "qwen2.5-coder:7b"),
        ProviderProfile(name: "OpenAI", kind: .openAICompatible, baseURL: "https://api.openai.com/v1", model: "gpt-4o-mini"),
        ProviderProfile(name: "OpenAI Responses", kind: .openAIResponses, baseURL: "https://api.openai.com/v1", model: "gpt-4.1"),
        ProviderProfile(name: "Claude", kind: .anthropic, baseURL: "https://api.anthropic.com", model: "claude-sonnet-4-5"),
        ProviderProfile(name: "DeepSeek（Anthropic 接口）", kind: .anthropic, baseURL: "https://api.deepseek.com/anthropic", model: "deepseek-chat"),
    ]
}

/// API keys live in the login Keychain, never in the JSON settings file.
enum KeychainStore {
    static let service = "com.harnessstudio.app.apikey"

    @discardableResult
    static func save(_ secret: String, account: String) -> Bool {
        delete(account: account)
        guard !secret.isEmpty else { return true }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(secret.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func load(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func delete(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let s = SecItemDelete(query as CFDictionary)
        return s == errSecSuccess || s == errSecItemNotFound
    }
}
