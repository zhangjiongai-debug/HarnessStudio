import Foundation
import Security

enum ProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case openAICompatible
    case anthropic
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .openAICompatible: return "OpenAI 兼容（Chat Completions）"
        case .anthropic: return "Anthropic 原生（Messages）"
        }
    }
}

struct ProviderProfile: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var kind: ProviderKind
    var baseURL: String
    var model: String
    var maxTokens: Int = 8192
    var temperature: Double? = nil
    var stream: Bool = true
    /// Newer OpenAI models want `max_completion_tokens` instead of `max_tokens`.
    var useMaxCompletionTokens: Bool = false
    var extraHeaders: [String: String] = [:]
    /// Whether the model takes image input. nil = guess from the model name (see `acceptsImages`).
    var supportsVision: Bool? = nil
    /// Last successfully fetched model list for this profile (nil = never fetched).
    var cachedModels: [CatalogModel]? = nil
    var cachedModelsAt: Date? = nil

    /// Trims the model id (and base URL) so typoed spaces don't get sent to the API.
    func normalized() -> ProviderProfile {
        var p = self
        p.model = p.model.trimmingCharacters(in: .whitespacesAndNewlines)
        p.baseURL = p.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        p.name = p.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return p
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
