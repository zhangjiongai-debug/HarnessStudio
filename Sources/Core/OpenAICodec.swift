import Foundation

/// OpenAI-compatible Chat Completions wire format (DeepSeek, Qwen, Kimi, GLM, Ollama, OpenAI…).
enum OpenAICodec {
    static func encodeRequest(_ r: ModelRequest, profile: ProviderProfile, stream: Bool, includeStreamUsage: Bool = true) -> JSONValue {
        var body: [String: JSONValue] = [
            "model": .string(profile.model),
            "messages": .array(encodeMessages(system: r.system, messages: r.messages, runtimeContext: r.runtimeContext)),
        ]
        if let maxTokens = r.maxTokens ?? profile.maxTokens, maxTokens > 0 {
            body[profile.useMaxCompletionTokens ? "max_completion_tokens" : "max_tokens"] = .number(Double(maxTokens))
        }
        if let t = r.temperature ?? profile.temperature { body["temperature"] = .number(t) }
        if !r.tools.isEmpty {
            body["tools"] = .array(r.tools.map { tool in
                .object(["type": "function", "function": .object([
                    "name": .string(tool.name),
                    "description": .string(tool.description),
                    "parameters": tool.inputSchema,
                ])])
            })
        }
        if stream {
            body["stream"] = true
            if includeStreamUsage {
                body["stream_options"] = .object(["include_usage": true])
            }
        }
        return .object(body)
    }

    static func encodeMessages(system: String, messages: [ChatMessage], runtimeContext: String = "") -> [JSONValue] {
        var out: [JSONValue] = []
        if !system.isEmpty { out.append(.object(["role": "system", "content": .string(system)])) }
        let lastAnchorIndex = messages.lastIndex { $0.isTaskAnchor } ?? -1
        for (idx, m) in messages.enumerated() {
            switch m.role {
            case .assistant:
                let text = m.blocks.compactMap { $0.textValue }.joined(separator: "\n")
                let keepReasoning = idx > lastAnchorIndex
                let reasoning = keepReasoning
                    ? m.blocks.compactMap { b -> String? in if case .thinking(let t) = b { return t }; return nil }.joined()
                    : ""
                let calls: [JSONValue] = m.toolUses.map { use in
                    .object(["id": .string(use.id), "type": "function", "function": .object([
                        "name": .string(use.name),
                        "arguments": .string(use.input.isNull ? "{}" : use.input.jsonString()),
                    ])])
                }
                var msg: [String: JSONValue] = ["role": "assistant"]
                msg["content"] = calls.isEmpty ? .string(text) : (text.isEmpty ? .null : .string(text))
                if !calls.isEmpty { msg["tool_calls"] = .array(calls) }
                if !reasoning.isEmpty { msg["reasoning_content"] = .string(reasoning) }
                out.append(.object(msg))
            case .user:
                var texts: [String] = []
                var images: [JSONValue] = []
                for b in m.blocks {
                    switch b {
                    case .toolResult(let id, let content, _):
                        out.append(.object(["role": "tool", "tool_call_id": .string(id), "content": .string(content.isEmpty ? "(no output)" : content)]))
                    case .text(let t): texts.append(t)
                    case .image(let ref):
                        if let data = ref.base64 {
                            images.append(.object(["type": "image_url", "image_url": .object(["url": .string("data:\(ref.mediaType);base64,\(data)")])]))
                        } else {
                            texts.append(ref.placeholder)
                        }
                    default: break
                    }
                }
                let text = texts.joined(separator: "\n")
                if !images.isEmpty {
                    // Content parts only when there is an image; plain strings are the most widely accepted form.
                    let parts: [JSONValue] = (text.isEmpty ? [] : [.object(["type": "text", "text": .string(text)])]) + images
                    out.append(.object(["role": "user", "content": .array(parts)]))
                } else if !texts.isEmpty {
                    out.append(.object(["role": "user", "content": .string(text)]))
                }
            }
        }
        if !runtimeContext.isEmpty {
            if let lastIdx = out.indices.last,
               var lastObj = out[lastIdx].objectValue,
               lastObj["role"]?.stringValue == "user" {
                if let s = lastObj["content"]?.stringValue {
                    lastObj["content"] = .string(s.isEmpty ? runtimeContext : "\(s)\n\n\(runtimeContext)")
                } else if var parts = lastObj["content"]?.arrayValue {
                    parts.append(.object(["type": "text", "text": .string(runtimeContext)]))
                    lastObj["content"] = .array(parts)
                }
                out[lastIdx] = .object(lastObj)
            } else {
                out.append(.object(["role": "user", "content": .string(runtimeContext)]))
            }
        }
        return out
    }

    static func parseArguments(_ v: JSONValue?) -> JSONValue {
        guard let v else { return .object([:]) }
        if case .string(let s) = v {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return .object([:]) }
            return JSONValue.parse(trimmed) ?? .object(["_raw": .string(s)])
        }
        return v
    }

    static func mapFinish(_ s: String?, hasTools: Bool) -> StopReason {
        switch s {
        case "length": return .maxTokens
        case "tool_calls", "function_call": return .toolUse
        case "stop", nil: return hasTools ? .toolUse : .endTurn
        default: return hasTools ? .toolUse : .endTurn
        }
    }

    static func decodeResponse(_ data: Data) throws -> ModelResponse {
        guard let root = JSONValue.parse(data: data) else {
            throw ProviderError.decoding("无法解析响应：\(String(decoding: data.prefix(500), as: UTF8.self))")
        }
        if let err = root["error"], !err.isNull {
            throw ProviderError.api(err["message"]?.stringValue ?? err.jsonString())
        }
        guard let choice = root["choices"]?[0], let msg = choice["message"] else {
            throw ProviderError.decoding("响应缺少 choices[0].message")
        }
        var blocks: [ContentBlock] = []
        if let r = (msg["reasoning_content"] ?? msg["reasoning"])?.stringValue, !r.isEmpty { blocks.append(.thinking(r)) }
        if let t = msg["content"]?.stringValue, !t.isEmpty { blocks.append(.text(t)) }
        for (i, call) in (msg["tool_calls"]?.arrayValue ?? []).enumerated() {
            let fn = call["function"]
            let id = call["id"]?.stringValue ?? "call_\(i)_\(UUID().uuidString.prefix(8))"
            blocks.append(.toolUse(id: id, name: fn?["name"]?.stringValue ?? "", input: parseArguments(fn?["arguments"])))
        }
        let usage = parseUsage(root["usage"])
        let hasTools = blocks.contains { $0.isToolUse }
        return ModelResponse(blocks: blocks, stopReason: mapFinish(choice["finish_reason"]?.stringValue, hasTools: hasTools), usage: usage)
    }

    static func parseUsage(_ u: JSONValue?, fallback: TokenUsage = TokenUsage()) -> TokenUsage {
        guard let u, !u.isNull else { return fallback }
        let input = u["prompt_tokens"]?.intValue ?? fallback.input
        let output = u["completion_tokens"]?.intValue ?? fallback.output
        let cacheRead = u["prompt_tokens_details"]?["cached_tokens"]?.intValue
            ?? u["prompt_cache_hit_tokens"]?.intValue
            ?? fallback.cacheRead
        let cacheWrite = u["prompt_tokens_details"]?["cache_creation_tokens"]?.intValue
            ?? fallback.cacheWrite
        return TokenUsage(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite)
    }

    /// Accumulates streamed chunks into a final response.
    final class StreamAccumulator {
        private var text = ""
        private var reasoning = ""
        private struct PartialCall {
            var id: String
            var hasGeneratedID: Bool
            var name: String
            var args: String
        }
        private var slots: [PartialCall] = []
        private var slotByID: [String: Int] = [:]
        private var activeSlotByIndex: [Int: Int] = [:]
        private var finish: String?
        private var usage = TokenUsage()
        private(set) var done = false
        private(set) var receivedAny = false

        /// Returns deltas for the UI. Throws on an in-stream error object.
        func consume(_ data: String) throws -> [StreamDelta] {
            if data.trimmingCharacters(in: .whitespaces) == "[DONE]" { done = true; return [] }
            guard let chunk = JSONValue.parse(data) else { return [] }
            if let err = chunk["error"], !err.isNull { throw ProviderError.api(err["message"]?.stringValue ?? err.jsonString()) }
            receivedAny = true
            if let u = chunk["usage"], !u.isNull {
                usage = OpenAICodec.parseUsage(u, fallback: usage)
            }
            guard let choice = chunk["choices"]?[0] else { return [] }
            var deltas: [StreamDelta] = []
            let delta = choice["delta"] ?? choice["message"]
            if let r = (delta?["reasoning_content"] ?? delta?["reasoning"])?.stringValue, !r.isEmpty {
                reasoning += r; deltas.append(.thinking(r))
            }
            if let t = delta?["content"]?.stringValue, !t.isEmpty { text += t; deltas.append(.text(t)) }
            for (pos, tc) in (delta?["tool_calls"]?.arrayValue ?? []).enumerated() {
                let rawIndex = tc["index"]?.intValue ?? pos
                let incomingID = tc["id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                let slotIdx: Int
                let isNew: Bool
                if let id = incomingID {
                    if let existing = slotByID[id] {
                        slotIdx = existing
                        activeSlotByIndex[rawIndex] = existing
                        isNew = false
                    } else if let existing = activeSlotByIndex[rawIndex], slots[existing].hasGeneratedID {
                        slots[existing].id = id
                        slots[existing].hasGeneratedID = false
                        slotByID[id] = existing
                        slotIdx = existing
                        isNew = false
                    } else {
                        slotIdx = slots.count
                        slots.append(PartialCall(id: id, hasGeneratedID: false, name: "", args: ""))
                        slotByID[id] = slotIdx
                        activeSlotByIndex[rawIndex] = slotIdx
                        isNew = true
                    }
                } else if let existing = activeSlotByIndex[rawIndex] {
                    slotIdx = existing
                    isNew = false
                } else {
                    slotIdx = slots.count
                    let genID = "call_\(rawIndex)_\(UUID().uuidString.prefix(8))"
                    slots.append(PartialCall(id: genID, hasGeneratedID: true, name: "", args: ""))
                    activeSlotByIndex[rawIndex] = slotIdx
                    isNew = true
                }
                if let n = tc["function"]?["name"]?.stringValue, !n.isEmpty {
                    let current = slots[slotIdx].name
                    if current.isEmpty {
                        slots[slotIdx].name = n
                    } else if current == n || current.hasSuffix(n) {
                        // Provider repeated the full tool name on a subsequent chunk; ignore.
                    } else if n.hasPrefix(current) {
                        slots[slotIdx].name = n
                    } else {
                        slots[slotIdx].name += n
                    }
                }
                var argPiece = ""
                if let a = tc["function"]?["arguments"] {
                    if case .string(let s) = a { argPiece = s } else if !a.isNull { argPiece = a.jsonString() }
                }
                slots[slotIdx].args += argPiece
                let partial = slots[slotIdx]
                if isNew { deltas.append(.toolStart(id: partial.id, name: partial.name)) }
                if !argPiece.isEmpty { deltas.append(.toolInput(id: partial.id, partialJSON: argPiece)) }
            }
            if let f = choice["finish_reason"]?.stringValue { finish = f }
            return deltas
        }

        func finishResponse() -> ModelResponse {
            var blocks: [ContentBlock] = []
            if !reasoning.isEmpty { blocks.append(.thinking(reasoning)) }
            if !text.isEmpty { blocks.append(.text(text)) }
            for c in slots {
                blocks.append(.toolUse(id: c.id, name: c.name, input: OpenAICodec.parseArguments(.string(c.args))))
            }
            let hasTools = !slots.isEmpty
            return ModelResponse(blocks: blocks, stopReason: OpenAICodec.mapFinish(finish, hasTools: hasTools), usage: usage)
        }
    }
}
