import Foundation

/// Anthropic Messages API wire format.
enum AnthropicCodec {
    private static let ephemeralCacheControl: JSONValue = .object(["type": "ephemeral"])

    static func encodeRequest(_ r: ModelRequest, profile: ProviderProfile, stream: Bool, cacheControl: Bool = true) -> JSONValue {
        let maxTokens = (r.maxTokens ?? profile.maxTokens).flatMap { $0 > 0 ? $0 : nil }
            ?? ProviderProfile.defaultAnthropicMaxTokens(model: profile.model)
        var encodedMessages = encodeMessages(r.messages)
        if cacheControl, encodedMessages.count >= 2 {
            let bpIndex = encodedMessages.count - 2
            if var msgObj = encodedMessages[bpIndex].objectValue,
               var contentArr = msgObj["content"]?.arrayValue,
               let lastIdx = contentArr.indices.last,
               var lastBlock = contentArr[lastIdx].objectValue {
                lastBlock["cache_control"] = ephemeralCacheControl
                contentArr[lastIdx] = .object(lastBlock)
                msgObj["content"] = .array(contentArr)
                encodedMessages[bpIndex] = .object(msgObj)
            }
        }
        if !r.runtimeContext.isEmpty {
            let ctxBlock: JSONValue = .object(["type": "text", "text": .string(r.runtimeContext)])
            if let lastIdx = encodedMessages.indices.last,
               var lastObj = encodedMessages[lastIdx].objectValue,
               lastObj["role"]?.stringValue == "user",
               var contentArr = lastObj["content"]?.arrayValue {
                contentArr.append(ctxBlock)
                lastObj["content"] = .array(contentArr)
                encodedMessages[lastIdx] = .object(lastObj)
            } else {
                encodedMessages.append(.object(["role": "user", "content": .array([ctxBlock])]))
            }
        }
        var body: [String: JSONValue] = [
            "model": .string(profile.model),
            "max_tokens": .number(Double(maxTokens)),
            "messages": .array(encodedMessages),
        ]
        if !r.system.isEmpty {
            if cacheControl {
                body["system"] = .array([
                    .object(["type": "text", "text": .string(r.system), "cache_control": ephemeralCacheControl]),
                ])
            } else {
                body["system"] = .string(r.system)
            }
        }
        if let t = r.temperature ?? profile.temperature { body["temperature"] = .number(t) }
        if !r.tools.isEmpty {
            var encodedTools: [JSONValue] = r.tools.map {
                .object(["name": .string($0.name), "description": .string($0.description), "input_schema": $0.inputSchema])
            }
            if cacheControl, let lastIdx = encodedTools.indices.last, var lastTool = encodedTools[lastIdx].objectValue {
                lastTool["cache_control"] = ephemeralCacheControl
                encodedTools[lastIdx] = .object(lastTool)
            }
            body["tools"] = .array(encodedTools)
        }
        if stream { body["stream"] = true }
        return .object(body)
    }

    static func encodeBlock(_ b: ContentBlock) -> JSONValue? {
        switch b {
        case .text(let t):
            return t.isEmpty ? nil : .object(["type": "text", "text": .string(t)])
        case .thinking, .reasoning:
            return nil // unsigned / opaque reasoning from other providers cannot be replayed
        case .toolUse(let id, let name, let input):
            let obj: JSONValue = input.objectValue != nil ? input : .object([:])
            return .object(["type": "tool_use", "id": .string(id), "name": .string(name), "input": obj])
        case .toolResult(let id, let content, let isError):
            var o: [String: JSONValue] = ["type": "tool_result", "tool_use_id": .string(id), "content": .string(content.isEmpty ? "(no output)" : content)]
            if isError { o["is_error"] = true }
            return .object(o)
        case .image(let ref):
            guard let data = ref.base64 else { return .object(["type": "text", "text": .string(ref.placeholder)]) }
            return .object(["type": "image", "source": .object(["type": "base64", "media_type": .string(ref.mediaType), "data": .string(data)])])
        }
    }

    /// Extracts a concise trailing conclusion when a model puts all reasoning in `thinking`
    /// and emits tool calls without any `text` block (preventing total amnesia on replay).
    static func condensedThinkingNote(_ thinking: String, maxChars: Int = 320) -> String? {
        let paragraphs = thinking
            .components(separatedBy: "\n\n")
            .map { $0.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !paragraphs.isEmpty else { return nil }
        var picked: [String] = []
        var total = 0
        for p in paragraphs.reversed() {
            if picked.isEmpty {
                let clipped = p.count > maxChars ? String(p.suffix(maxChars)) : p
                picked.append(clipped)
                total += clipped.count
            } else if total + 3 + p.count <= maxChars {
                picked.append(p)
                total += 3 + p.count
            } else {
                break
            }
        }
        let joined = picked.reversed().joined(separator: " | ")
        return joined.isEmpty ? nil : "[Reasoning note] \(joined)"
    }

    /// Merges consecutive same-role messages (the API requires alternation) and orders
    /// tool_result blocks first, then images, then text in a user turn.
    static func encodeMessages(_ messages: [ChatMessage]) -> [JSONValue] {
        var merged: [(ChatRole, [ContentBlock])] = []
        for m in messages {
            var msgBlocks = m.blocks
            if m.role == .assistant, m.hasToolUse {
                let hasVisibleText = msgBlocks.contains {
                    if case .text(let t) = $0 { return !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    return false
                }
                if !hasVisibleText {
                    let combinedThinking = msgBlocks.compactMap { b -> String? in
                        if case .thinking(let t) = b { return t }
                        return nil
                    }.joined(separator: "\n\n")
                    if let note = condensedThinkingNote(combinedThinking) {
                        msgBlocks.insert(.text(note), at: 0)
                    }
                }
            }
            if let last = merged.last, last.0 == m.role {
                merged[merged.count - 1].1.append(contentsOf: msgBlocks)
            } else {
                merged.append((m.role, msgBlocks))
            }
        }
        return merged.map { role, blocks in
            var ordered = blocks
            if role == .user {
                ordered = blocks.filter { $0.isToolResult } + blocks.filter { $0.imageValue != nil }
                    + blocks.filter { !$0.isToolResult && $0.imageValue == nil }
            }
            var content = ordered.compactMap(encodeBlock)
            if content.isEmpty { content = [.object(["type": "text", "text": "(empty)"])] }
            return .object(["role": .string(role.rawValue), "content": .array(content)])
        }
    }

    static func mapStop(_ s: String?, hasTools: Bool) -> StopReason {
        switch s {
        case "tool_use": return .toolUse
        case "max_tokens": return .maxTokens
        case "end_turn", "stop_sequence", nil: return hasTools ? .toolUse : .endTurn
        default: return hasTools ? .toolUse : .endTurn
        }
    }

    static func decodeBlock(_ v: JSONValue) -> ContentBlock? {
        switch v["type"]?.stringValue {
        case "text": return .text(v["text"]?.stringValue ?? "")
        case "thinking": return .thinking(v["thinking"]?.stringValue ?? "")
        case "tool_use": return .toolUse(id: v["id"]?.stringValue ?? UUID().uuidString, name: v["name"]?.stringValue ?? "", input: v["input"] ?? .object([:]))
        default: return nil
        }
    }

    static func decodeResponse(_ data: Data) throws -> ModelResponse {
        guard let root = JSONValue.parse(data: data) else {
            throw ProviderError.decoding("无法解析响应：\(String(decoding: data.prefix(500), as: UTF8.self))")
        }
        if root["type"]?.stringValue == "error" || (root["error"].map { !$0.isNull } ?? false) {
            throw ProviderError.api(root["error"]?["message"]?.stringValue ?? root.jsonString())
        }
        let blocks = (root["content"]?.arrayValue ?? []).compactMap(decodeBlock)
        let u = root["usage"]
        let rawIn = u?["input_tokens"]?.intValue ?? 0
        let cacheRead = u?["cache_read_input_tokens"]?.intValue ?? 0
        let cacheWrite = u?["cache_creation_input_tokens"]?.intValue ?? 0
        let usage = TokenUsage(input: rawIn + cacheRead + cacheWrite,
                               output: u?["output_tokens"]?.intValue ?? 0,
                               cacheRead: cacheRead,
                               cacheWrite: cacheWrite)
        return ModelResponse(blocks: blocks, stopReason: mapStop(root["stop_reason"]?.stringValue, hasTools: blocks.contains { $0.isToolUse }), usage: usage)
    }

    final class StreamAccumulator {
        private enum Partial { case text(String), thinking(String), tool(id: String, name: String, json: String) }
        private var parts: [Int: Partial] = [:]
        private var stop: String?
        private var rawInput = 0
        private var outputTokens = 0
        private var cacheReadTokens = 0
        private var cacheWriteTokens = 0
        private(set) var done = false
        private(set) var receivedAny = false

        func consume(event: String?, data: String) throws -> [StreamDelta] {
            guard let v = JSONValue.parse(data) else { return [] }
            receivedAny = true
            let type = v["type"]?.stringValue ?? event
            var deltas: [StreamDelta] = []
            switch type {
            case "message_start":
                let u = v["message"]?["usage"]
                rawInput = u?["input_tokens"]?.intValue ?? 0
                outputTokens = u?["output_tokens"]?.intValue ?? 0
                cacheReadTokens = u?["cache_read_input_tokens"]?.intValue ?? 0
                cacheWriteTokens = u?["cache_creation_input_tokens"]?.intValue ?? 0
            case "content_block_start":
                let idx = v["index"]?.intValue ?? parts.count
                let cb = v["content_block"]
                switch cb?["type"]?.stringValue {
                case "tool_use":
                    let id = cb?["id"]?.stringValue ?? UUID().uuidString
                    let name = cb?["name"]?.stringValue ?? ""
                    parts[idx] = .tool(id: id, name: name, json: "")
                    deltas.append(.toolStart(id: id, name: name))
                case "thinking": parts[idx] = .thinking(cb?["thinking"]?.stringValue ?? "")
                default:
                    let t = cb?["text"]?.stringValue ?? ""
                    parts[idx] = .text(t)
                    if !t.isEmpty { deltas.append(.text(t)) }
                }
            case "content_block_delta":
                let idx = v["index"]?.intValue ?? 0
                let d = v["delta"]
                switch d?["type"]?.stringValue {
                case "text_delta":
                    let t = d?["text"]?.stringValue ?? ""
                    if case .text(let cur)? = parts[idx] { parts[idx] = .text(cur + t) } else { parts[idx] = .text(t) }
                    deltas.append(.text(t))
                case "thinking_delta":
                    let t = d?["thinking"]?.stringValue ?? ""
                    if case .thinking(let cur)? = parts[idx] { parts[idx] = .thinking(cur + t) } else { parts[idx] = .thinking(t) }
                    deltas.append(.thinking(t))
                case "input_json_delta":
                    let p = d?["partial_json"]?.stringValue ?? ""
                    if case .tool(let id, let name, let json)? = parts[idx] {
                        parts[idx] = .tool(id: id, name: name, json: json + p)
                        deltas.append(.toolInput(id: id, partialJSON: p))
                    }
                default: break
                }
            case "message_delta":
                if let s = v["delta"]?["stop_reason"]?.stringValue { stop = s }
                let u = v["usage"]
                if let o = u?["output_tokens"]?.intValue { outputTokens = o }
                if let i = u?["input_tokens"]?.intValue, i > 0 { rawInput = i }
                if let cr = u?["cache_read_input_tokens"]?.intValue, cr > 0 { cacheReadTokens = cr }
                if let cw = u?["cache_creation_input_tokens"]?.intValue, cw > 0 { cacheWriteTokens = cw }
            case "message_stop": done = true
            case "error": throw ProviderError.api(v["error"]?["message"]?.stringValue ?? data)
            default: break
            }
            return deltas
        }

        func finishResponse() -> ModelResponse {
            var blocks: [ContentBlock] = []
            for key in parts.keys.sorted() {
                switch parts[key]! {
                case .text(let t): if !t.isEmpty { blocks.append(.text(t)) }
                case .thinking(let t): if !t.isEmpty { blocks.append(.thinking(t)) }
                case .tool(let id, let name, let json):
                    let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
                    let input = trimmed.isEmpty ? JSONValue.object([:]) : (JSONValue.parse(trimmed) ?? .object(["_raw": .string(json)]))
                    blocks.append(.toolUse(id: id, name: name, input: input))
                }
            }
            let usage = TokenUsage(input: rawInput + cacheReadTokens + cacheWriteTokens,
                                   output: outputTokens,
                                   cacheRead: cacheReadTokens,
                                   cacheWrite: cacheWriteTokens)
            return ModelResponse(blocks: blocks, stopReason: AnthropicCodec.mapStop(stop, hasTools: blocks.contains { $0.isToolUse }), usage: usage)
        }
    }
}
