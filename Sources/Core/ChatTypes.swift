import Foundation

enum ChatRole: String, Codable, Sendable { case user, assistant }

/// Provider-neutral content block. Both wire formats are encoded from / decoded into these.
enum ContentBlock: Codable, Equatable, Sendable {
    case text(String)
    case thinking(String)
    case toolUse(id: String, name: String, input: JSONValue)
    case toolResult(toolUseId: String, content: String, isError: Bool)
    case image(ImageRef)

    private enum CodingKeys: String, CodingKey { case type, text, id, name, input, toolUseId, content, isError, image }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "text": self = .text(try c.decode(String.self, forKey: .text))
        case "thinking": self = .thinking(try c.decode(String.self, forKey: .text))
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
    var isToolResult: Bool { if case .toolResult = self { return true }; return false }
    var isToolUse: Bool { if case .toolUse = self { return true }; return false }
    var imageValue: ImageRef? { if case .image(let r) = self { return r }; return nil }
}

struct ChatMessage: Codable, Equatable, Identifiable, Sendable {
    var id: UUID = UUID()
    var role: ChatRole
    var blocks: [ContentBlock]
    var date: Date = Date()
    /// Marks harness-injected user messages (background results, team events, reminders…).
    var synthetic: Bool = false

    init(role: ChatRole, blocks: [ContentBlock], synthetic: Bool = false) {
        self.role = role; self.blocks = blocks; self.synthetic = synthetic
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
    /// For models without image input: every image becomes its text placeholder.
    func replacingImagesWithPlaceholders() -> ChatMessage {
        guard blocks.contains(where: { $0.imageValue != nil }) else { return self }
        var m = self
        m.blocks = blocks.map { b in if case .image(let r) = b { return .text(r.placeholder) }; return b }
        return m
    }
    var isToolResultMessage: Bool { role == .user && blocks.contains { $0.isToolResult } }
}

struct ToolSpec: Codable, Equatable, Sendable {
    var name: String
    var description: String
    var inputSchema: JSONValue
}

struct TokenUsage: Codable, Equatable, Sendable {
    var input: Int = 0
    var output: Int = 0
    var total: Int { input + output }
    static func + (a: TokenUsage, b: TokenUsage) -> TokenUsage { TokenUsage(input: a.input + b.input, output: a.output + b.output) }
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
    var maxTokens: Int
    var temperature: Double?
}
