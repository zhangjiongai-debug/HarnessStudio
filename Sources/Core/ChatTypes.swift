import Foundation

enum ChatRole: String, Codable, Sendable { case user, assistant }

/// Provider-neutral content block. Both wire formats are encoded from / decoded into these.
enum ContentBlock: Codable, Equatable, Sendable {
    case text(String)
    case thinking(String)
    /// Responses API stateless (`store: false`) reasoning state for lossless multi-turn replay and KV-cache prefix continuity.
    case reasoning(id: String?, summary: [String], encryptedContent: String)
    case toolUse(id: String, name: String, input: JSONValue)
    case toolResult(toolUseId: String, content: String, isError: Bool)
    case image(ImageRef)

    private enum CodingKeys: String, CodingKey { case type, text, id, summary, encryptedContent, name, input, toolUseId, content, isError, image }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "text": self = .text(try c.decode(String.self, forKey: .text))
        case "thinking": self = .thinking(try c.decode(String.self, forKey: .text))
        case "reasoning":
            self = .reasoning(
                id: try c.decodeIfPresent(String.self, forKey: .id),
                summary: (try? c.decode([String].self, forKey: .summary)) ?? [],
                encryptedContent: try c.decode(String.self, forKey: .encryptedContent)
            )
        case "tool_use":
            self = .toolUse(id: try c.decode(String.self, forKey: .id), name: try c.decode(String.self, forKey: .name),
                            input: try c.decode(JSONValue.self, forKey: .input))
        case "image": self = .image(try c.decode(ImageRef.self, forKey: .image))
        default:
            self = .toolResult(toolUseId: try c.decode(String.self, forKey: .toolUseId),
                               content: try c.decode(String.self, forKey: .content),
                               isError: (try? c.decode(Bool.self, forKey: .isError)) ?? false)
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let t): try c.encode("text", forKey: .type); try c.encode(t, forKey: .text)
        case .thinking(let t): try c.encode("thinking", forKey: .type); try c.encode(t, forKey: .text)
        case .reasoning(let id, let summary, let encryptedContent):
            try c.encode("reasoning", forKey: .type)
            try c.encodeIfPresent(id, forKey: .id)
            if !summary.isEmpty { try c.encode(summary, forKey: .summary) }
            try c.encode(encryptedContent, forKey: .encryptedContent)
        case .toolUse(let id, let name, let input):
            try c.encode("tool_use", forKey: .type); try c.encode(id, forKey: .id)
            try c.encode(name, forKey: .name); try c.encode(input, forKey: .input)
        case .toolResult(let id, let content, let isError):
            try c.encode("tool_result", forKey: .type); try c.encode(id, forKey: .toolUseId)
            try c.encode(content, forKey: .content); try c.encode(isError, forKey: .isError)
        case .image(let ref): try c.encode("image", forKey: .type); try c.encode(ref, forKey: .image)
        }
    }

    var textValue: String? { if case .text(let t) = self { return t }; return nil }
    var isReasoning: Bool { if case .reasoning = self { return true }; return false }
    var isToolResult: Bool { if case .toolResult = self { return true }; return false }
    var isToolUse: Bool { if case .toolUse = self { return true }; return false }
    var imageValue: ImageRef? { if case .image(let r) = self { return r }; return nil }
}

struct ChatMessage: Codable, Equatable, Identifiable, Sendable {
    static let compactionPrefixes = ["[Context compacted]\n", "[Reactive compact]\n", "[Compacted on request]\n", "[Manual compact]\n"]

    var id: UUID = UUID()
    var role: ChatRole
    var blocks: [ContentBlock]
    var date: Date = Date()
    /// Marks harness-injected user messages (background results, team events, reminders…).
    var synthetic: Bool = false
    /// On a compaction summary, preserves the active task's user request across repeated compactions.
    var compactedRequest: String? = nil
    /// On a compaction summary, preserves the active task's reference images across repeated compactions.
    var compactedImages: [ImageRef]? = nil

    init(role: ChatRole, blocks: [ContentBlock], synthetic: Bool = false, compactedRequest: String? = nil, compactedImages: [ImageRef]? = nil) {
        self.role = role
        self.blocks = blocks
        self.synthetic = synthetic
        self.compactedRequest = compactedRequest
        self.compactedImages = compactedImages
    }
    static func user(_ text: String, synthetic: Bool = false) -> ChatMessage {
        ChatMessage(role: .user, blocks: [.text(text)], synthetic: synthetic)
    }
    static func assistant(_ text: String) -> ChatMessage { ChatMessage(role: .assistant, blocks: [.text(text)]) }

    var text: String { blocks.compactMap { $0.textValue }.joined(separator: "\n") }
    var toolUses: [(id: String, name: String, input: JSONValue)] {
        blocks.compactMap { if case .toolUse(let i, let n, let inp) = $0 { return (i, n, inp) }; return nil }
    }
    var hasToolUse: Bool { blocks.contains { $0.isToolUse } }
    var images: [ImageRef] { blocks.compactMap { $0.imageValue } }
    /// Replaces images not in `keeping` with their text placeholder (empty `keeping` replaces every image).
    func replacingImagesWithPlaceholders(keeping: Set<ImageRef> = []) -> ChatMessage {
        guard blocks.contains(where: { if let r = $0.imageValue { return !keeping.contains(r) }; return false }) else { return self }
        var m = self
        m.blocks = blocks.map { b in
            if case .image(let r) = b, !keeping.contains(r) { return .text(r.placeholder) }
            return b
        }
        return m
    }
    /// Drops opaque `encryptedContent` blobs before serializing history for human/LLM summarization.
    func strippingEncryptedReasoning() -> ChatMessage {
        guard blocks.contains(where: { $0.isReasoning }) else { return self }
        var m = self
        m.blocks = blocks.filter { !$0.isReasoning }
        return m
    }
    var isToolResultMessage: Bool { role == .user && blocks.contains { $0.isToolResult } }
    var isRealUserRequest: Bool { role == .user && !synthetic && !isToolResultMessage }
    var isCompactionSummary: Bool {
        guard role == .user else { return false }
        if compactedRequest != nil || compactedImages != nil { return true }
        guard synthetic else { return false }
        let t = text
        return Self.compactionPrefixes.contains { t.hasPrefix($0) }
    }
    /// True when this message anchors a user task (either a real user prompt or a compaction summary carrying one).
    var isTaskAnchor: Bool { isRealUserRequest || isCompactionSummary }
    /// User request text carried by this task anchor.
    var taskRequest: String {
        if let r = compactedRequest { return r }
        if isCompactionSummary {
            let start = "\n\nCurrent user request:\n"
            let end = "\n\nConversation summary (reference only):\n"
            let t = text
            if let r1 = t.range(of: start), let r2 = t.range(of: end, range: r1.upperBound..<t.endIndex) {
                return String(t[r1.upperBound..<r2.lowerBound])
            }
        }
        return text
    }
    /// Reference images belonging to the user task anchored by this message.
    var taskImages: [ImageRef] { compactedImages ?? images }
}

struct ToolSpec: Codable, Equatable, Sendable {
    var name: String
    var description: String
    var inputSchema: JSONValue
}

struct TokenUsage: Codable, Equatable, Sendable {
    var input: Int = 0
    var output: Int = 0
    var cacheRead: Int = 0
    var cacheWrite: Int = 0

    var total: Int { input + output }

    init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        input = try c.decodeIfPresent(Int.self, forKey: .input) ?? 0
        output = try c.decodeIfPresent(Int.self, forKey: .output) ?? 0
        cacheRead = try c.decodeIfPresent(Int.self, forKey: .cacheRead) ?? 0
        cacheWrite = try c.decodeIfPresent(Int.self, forKey: .cacheWrite) ?? 0
    }

    static func + (a: TokenUsage, b: TokenUsage) -> TokenUsage {
        TokenUsage(input: a.input + b.input,
                   output: a.output + b.output,
                   cacheRead: a.cacheRead + b.cacheRead,
                   cacheWrite: a.cacheWrite + b.cacheWrite)
    }
}

enum UsageCategory: String, Codable, Equatable, Sendable {
    case main
    case memory
    case compaction
    case title
    case workflow
    case subagent
    case teammate
}

struct UsageEntry: Codable, Equatable, Identifiable, Sendable {
    var id: UUID = UUID()
    var date: Date = Date()
    var category: UsageCategory
    var providerName: String
    var model: String
    var usage: TokenUsage
}

enum StopReason: String, Codable, Sendable { case endTurn = "end_turn", toolUse = "tool_use", maxTokens = "max_tokens", other }

struct ModelResponse: Sendable {
    var blocks: [ContentBlock]
    var stopReason: StopReason
    var usage: TokenUsage
    var text: String { blocks.compactMap { $0.textValue }.joined(separator: "\n") }
}

/// Incremental output while a response streams.
enum StreamDelta: Sendable {
    case text(String)
    case thinking(String)
    case toolStart(id: String, name: String)
    case toolInput(id: String, partialJSON: String)
}

struct ModelRequest: Sendable {
    var system: String
    var messages: [ChatMessage]
    var tools: [ToolSpec]
    var maxTokens: Int? = nil
    var temperature: Double? = nil
    var runtimeContext: String = ""
    var promptCacheKey: String? = nil
}

/// Keep title requests bounded and omit tool traffic, reasoning and injected messages.
enum SessionTitle {
    static func transcript(_ messages: [ChatMessage]) -> String {
        var lines: [String] = []
        for message in messages.reversed() {
            if let request = message.compactedRequest {
                lines.append("用户：\(request.prefix(500))")
            } else {
                guard !message.synthetic, !message.isToolResultMessage, !message.hasToolUse,
                      message.role == .user || message.role == .assistant else { continue }
                let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                lines.append((message.role == .user ? "用户：" : "助手：") + text.prefix(500))
            }
            if lines.count == 8 { break }
        }
        return lines.reversed().joined(separator: "\n")
    }

    static func clean(_ response: String) -> String? {
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "《》“”「」\"。*#`"))
        var text = response.trimmingCharacters(in: trim)
        if text.hasPrefix("标题：") || text.hasPrefix("标题:") {
            text = String(text.dropFirst(3)).trimmingCharacters(in: trim)
        }
        guard (4...16).contains(text.count), !text.contains(where: \.isNewline) else { return nil }
        return text
    }
}
