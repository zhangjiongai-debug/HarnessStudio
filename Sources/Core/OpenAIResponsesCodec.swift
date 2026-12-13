import Foundation

/// OpenAI Responses API wire format (`POST /v1/responses`).
enum OpenAIResponsesCodec {
    static func encodeRequest(_ r: ModelRequest, profile: ProviderProfile, stream: Bool, includeEncryptedReasoning: Bool = true) -> JSONValue {
        // ChatGPT plan usage (preview) rejects max_output_tokens / temperature and wants function tools in a namespace.
        let chatGPT = profile.kind == .chatGPT
        let namespace: String? = chatGPT ? ChatGPTOAuth.toolNamespace : nil
        var body: [String: JSONValue] = [
            "model": .string(profile.model),
            "input": .array(encodeInput(messages: r.messages, runtimeContext: r.runtimeContext,
                                        toolNamespace: namespace, includeEncryptedReasoning: includeEncryptedReasoning)),
            "store": false,
        ]
        if includeEncryptedReasoning {
            body["include"] = .array([.string("reasoning.encrypted_content")])
        }
        if !r.system.isEmpty {
            body["instructions"] = .string(r.system)
        }
        if let cacheKey = r.promptCacheKey, !cacheKey.isEmpty {
            body["prompt_cache_key"] = .string(cacheKey)
        }
        if !chatGPT, let maxTokens = r.maxTokens ?? profile.maxTokens, maxTokens > 0 {
            body["max_output_tokens"] = .number(Double(maxTokens))
        }
        if !chatGPT, let t = r.temperature ?? profile.temperature {
            body["temperature"] = .number(t)
        }
        if let effort = profile.reasoningEffort {
            body["reasoning"] = .object(["effort": .string(effort.rawValue)])
        }
        if !r.tools.isEmpty {
            let functions: [JSONValue] = r.tools.map { tool in
                .object([
                    "type": "function",
                    "name": .string(tool.name),
                    "description": .string(tool.description),
                    "parameters": tool.inputSchema,
                ])
            }
            if let namespace {
                body["tools"] = .array([.object([
                    "type": "namespace",
                    "name": .string(namespace),
                    "description": "Local HarnessStudio agent tools (files, shell, tasks, MCP).",
                    "tools": .array(functions),
                ])])
            } else {
                body["tools"] = .array(functions)
            }
        }
        if stream {
            body["stream"] = true
        }
        return .object(body)
    }

    static func encodeInput(messages: [ChatMessage], runtimeContext: String = "", toolNamespace: String? = nil, includeEncryptedReasoning: Bool = true) -> [JSONValue] {
        var out: [JSONValue] = []
        for m in messages {
            switch m.role {
            case .assistant:
                var pendingText: [String] = []
                func flushText() {
                    guard !pendingText.isEmpty else { return }
                    let text = pendingText.joined(separator: "\n")
                    pendingText.removeAll()
                    guard !text.isEmpty else { return }
                    out.append(.object([
                        "type": "message",
                        "role": "assistant",
                        "content": .array([
                            .object(["type": "output_text", "text": .string(text)]),
                        ]),
                    ]))
                }
                for b in m.blocks {
                    switch b {
                    case .text(let t):
                        if !t.isEmpty { pendingText.append(t) }
                    case .reasoning(let id, let summary, let encrypted):
                        guard includeEncryptedReasoning, !encrypted.isEmpty else { continue }
                        flushText()
                        var item: [String: JSONValue] = [
                            "type": "reasoning",
                            "summary": .array(summary.map { .object(["type": "summary_text", "text": .string($0)]) }),
                            "encrypted_content": .string(encrypted),
                        ]
                        if let id, !id.isEmpty { item["id"] = .string(id) }
                        out.append(.object(item))
                    case .toolUse(let id, let name, let input):
                        flushText()
                        var call: [String: JSONValue] = [
                            "type": "function_call",
                            "call_id": .string(id),
                            "name": .string(name),
                            "arguments": .string(input.isNull ? "{}" : input.jsonString()),
                        ]
                        if let toolNamespace { call["namespace"] = .string(toolNamespace) }
                        out.append(.object(call))
                    default:
                        break
                    }
                }
                flushText()
            case .user:
                var texts: [String] = []
                var images: [JSONValue] = []
                for b in m.blocks {
                    switch b {
                    case .toolResult(let id, let content, _):
                        out.append(.object([
                            "type": "function_call_output",
                            "call_id": .string(id),
                            "output": .string(content.isEmpty ? "(no output)" : content),
                        ]))
                    case .text(let t):
                        texts.append(t)
                    case .image(let ref):
                        if let data = ref.base64 {
                            images.append(.object([
                                "type": "input_image",
                                "image_url": .string("data:\(ref.mediaType);base64,\(data)"),
                            ]))
                        } else {
                            texts.append(ref.placeholder)
                        }
                    default:
                        break
                    }
                }
                let text = texts.joined(separator: "\n")
                var parts: [JSONValue] = []
                if !text.isEmpty {
                    parts.append(.object(["type": "input_text", "text": .string(text)]))
                }
                parts.append(contentsOf: images)
                if !parts.isEmpty {
                    out.append(.object([
                        "type": "message",
                        "role": "user",
                        "content": .array(parts),
                    ]))
                }
            }
        }
        if !runtimeContext.isEmpty {
            let ctxPart: JSONValue = .object(["type": "input_text", "text": .string(runtimeContext)])
            if let lastIdx = out.indices.last,
               var lastObj = out[lastIdx].objectValue,
               lastObj["type"]?.stringValue == "message",
               lastObj["role"]?.stringValue == "user",
               var parts = lastObj["content"]?.arrayValue {
                parts.append(ctxPart)
                lastObj["content"] = .array(parts)
                out[lastIdx] = .object(lastObj)
            } else {
                out.append(.object([
                    "type": "message",
                    "role": "user",
                    "content": .array([ctxPart]),
                ]))
            }
        }
        return out
    }

    static func mapStop(status: String?, incompleteReason: String?, hasTools: Bool) -> StopReason {
        if status == "incomplete" {
            if incompleteReason == "max_output_tokens" || incompleteReason == "max_tokens" || incompleteReason == nil {
                return .maxTokens
            }
        }
        return hasTools ? .toolUse : .endTurn
    }

    static func parseUsage(_ u: JSONValue?, fallback: TokenUsage = TokenUsage()) -> TokenUsage {
        guard let u, !u.isNull else { return fallback }
        let input = u["input_tokens"]?.intValue ?? u["prompt_tokens"]?.intValue ?? fallback.input
        let output = u["output_tokens"]?.intValue ?? u["completion_tokens"]?.intValue ?? fallback.output
        let cacheRead = u["input_tokens_details"]?["cached_tokens"]?.intValue
            ?? u["prompt_tokens_details"]?["cached_tokens"]?.intValue
            ?? fallback.cacheRead
        let cacheWrite = u["input_tokens_details"]?["cache_creation_tokens"]?.intValue
            ?? fallback.cacheWrite
        return TokenUsage(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite)
    }

    static func extractReasoningSummaryParts(_ item: JSONValue?) -> [String] {
        guard let item else { return [] }
        let summaryParts = (item["summary"]?.arrayValue ?? []).compactMap { part -> String? in
            let t = part["text"]?.stringValue ?? ""
            return t.isEmpty ? nil : t
        }
        if !summaryParts.isEmpty { return summaryParts }
        return (item["content"]?.arrayValue ?? []).compactMap { part -> String? in
            let t = part["text"]?.stringValue ?? ""
            return t.isEmpty ? nil : t
        }
    }

    static func extractReasoningText(_ item: JSONValue) -> String {
        let contentParts = (item["content"]?.arrayValue ?? []).compactMap { part -> String? in
            let t = part["text"]?.stringValue ?? ""
            return t.isEmpty ? nil : t
        }
        if !contentParts.isEmpty {
            return contentParts.joined(separator: "\n\n")
        }
        let summaryParts = (item["summary"]?.arrayValue ?? []).compactMap { part -> String? in
            let t = part["text"]?.stringValue ?? ""
            return t.isEmpty ? nil : t
        }
        return summaryParts.joined(separator: "\n\n")
    }

    static func extractMessageText(_ item: JSONValue) -> String {
        if let s = item["content"]?.stringValue, !s.isEmpty {
            return s
        }
        var pieces: [String] = []
        for part in item["content"]?.arrayValue ?? [] {
            switch part["type"]?.stringValue {
            case "output_text", "text", nil:
                if let t = part["text"]?.stringValue, !t.isEmpty { pieces.append(t) }
            case "refusal":
                if let r = (part["refusal"] ?? part["text"])?.stringValue, !r.isEmpty { pieces.append(r) }
            default:
                break
            }
        }
        return pieces.joined()
    }

    static func decodeOutputItems(_ item: JSONValue, fallbackIndex: Int) -> [ContentBlock] {
        switch item["type"]?.stringValue {
        case "reasoning":
            let r = extractReasoningText(item)
            let summaryParts = extractReasoningSummaryParts(item)
            let itemID = nonEmpty(item["id"]?.stringValue)
            let encrypted = nonEmpty(item["encrypted_content"]?.stringValue)
            var items: [ContentBlock] = []
            if !r.isEmpty { items.append(.thinking(r)) }
            if let encrypted { items.append(.reasoning(id: itemID, summary: summaryParts, encryptedContent: encrypted)) }
            return items
        case "message":
            let t = extractMessageText(item)
            return t.isEmpty ? [] : [.text(t)]
        case "function_call":
            let callID = nonEmpty(item["call_id"]?.stringValue)
                ?? nonEmpty(item["id"]?.stringValue)
                ?? "call_\(fallbackIndex)_\(UUID().uuidString.prefix(8))"
            let name = item["name"]?.stringValue ?? ""
            let input = OpenAICodec.parseArguments(item["arguments"])
            return [.toolUse(id: callID, name: name, input: input)]
        default:
            return []
        }
    }

    static func decodeOutputItem(_ item: JSONValue, fallbackIndex: Int) -> ContentBlock? {
        decodeOutputItems(item, fallbackIndex: fallbackIndex).first
    }

    static func decodeResponse(_ data: Data) throws -> ModelResponse {
        guard let root = JSONValue.parse(data: data) else {
            throw ProviderError.decoding("无法解析响应：\(String(decoding: data.prefix(500), as: UTF8.self))")
        }
        if root["type"]?.stringValue == "error" || (root["error"].map { !$0.isNull } ?? false) {
            throw ProviderError.api(root["error"]?["message"]?.stringValue ?? root["message"]?.stringValue ?? root["error"]?.jsonString() ?? root.jsonString())
        }
        let resp = (root["output"] != nil || root["object"]?.stringValue == "response") ? root : (root["response"] ?? root)
        if resp["status"]?.stringValue == "failed" || (resp["error"].map { !$0.isNull } ?? false) {
            throw ProviderError.api(resp["error"]?["message"]?.stringValue ?? resp["error"]?.jsonString() ?? "Response failed")
        }
        guard resp["output"] != nil || resp["output_text"] != nil else {
            throw ProviderError.decoding("响应缺少 output 字段")
        }
        var blocks: [ContentBlock] = []
        for (i, item) in (resp["output"]?.arrayValue ?? []).enumerated() {
            blocks.append(contentsOf: decodeOutputItems(item, fallbackIndex: i))
        }
        if blocks.isEmpty, let fallbackText = resp["output_text"]?.stringValue, !fallbackText.isEmpty {
            blocks.append(.text(fallbackText))
        }
        let usage = parseUsage(resp["usage"])
        let hasTools = blocks.contains { $0.isToolUse }
        let stop = mapStop(status: resp["status"]?.stringValue,
                           incompleteReason: resp["incomplete_details"]?["reason"]?.stringValue,
                           hasTools: hasTools)
        return ModelResponse(blocks: blocks, stopReason: stop, usage: usage)
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s
    }

    /// Accumulates OpenAI Responses SSE events into UI stream deltas and a final `ModelResponse`.
    final class StreamAccumulator {
        private enum Slot {
            case text(text: String, sawDelta: Bool)
            case thinking(id: String?, text: String, summaryParts: [String], encryptedContent: String?, sawDelta: Bool, lastSummaryIndex: Int)
            case tool(callID: String, name: String, args: String, sawDelta: Bool, emittedStart: Bool)
        }

        private var slots: [Int: Slot] = [:]
        private var itemIndexByID: [String: Int] = [:]
        private var nextFallbackIndex = 10_000
        private var status: String?
        private var incompleteReason: String?
        private var usage = TokenUsage()
        private(set) var done = false
        private(set) var receivedAny = false

        private func resolveIndex(_ v: JSONValue) -> Int {
            let itemID = OpenAIResponsesCodec.nonEmpty(v["item_id"]?.stringValue)
                ?? OpenAIResponsesCodec.nonEmpty(v["item"]?["id"]?.stringValue)
            if let idx = v["output_index"]?.intValue {
                if let itemID { itemIndexByID[itemID] = idx }
                return idx
            }
            if let itemID, let idx = itemIndexByID[itemID] {
                return idx
            }
            let idx = nextFallbackIndex
            nextFallbackIndex += 1
            if let itemID { itemIndexByID[itemID] = idx }
            return idx
        }

        func consume(event: String?, data: String) throws -> [StreamDelta] {
            if data.trimmingCharacters(in: .whitespaces) == "[DONE]" {
                done = true
                return []
            }
            guard let v = JSONValue.parse(data) else { return [] }
            receivedAny = true
            if let u = v["usage"], !u.isNull {
                usage = OpenAIResponsesCodec.parseUsage(u, fallback: usage)
            }
            let type = v["type"]?.stringValue ?? event
            var deltas: [StreamDelta] = []

            switch type {
            case "response.output_item.added":
                let idx = resolveIndex(v)
                let item = v["item"]
                switch item?["type"]?.stringValue {
                case "function_call":
                    let callID = OpenAIResponsesCodec.nonEmpty(item?["call_id"]?.stringValue)
                        ?? OpenAIResponsesCodec.nonEmpty(item?["id"]?.stringValue)
                        ?? "call_\(idx)_\(UUID().uuidString.prefix(8))"
                    let name = item?["name"]?.stringValue ?? ""
                    let initArgs = item?["arguments"]?.stringValue ?? ""
                    slots[idx] = .tool(callID: callID, name: name, args: initArgs, sawDelta: !initArgs.isEmpty, emittedStart: true)
                    deltas.append(.toolStart(id: callID, name: name))
                    if !initArgs.isEmpty {
                        deltas.append(.toolInput(id: callID, partialJSON: initArgs))
                    }
                case "reasoning":
                    let itemID = OpenAIResponsesCodec.nonEmpty(item?["id"]?.stringValue)
                    let enc = OpenAIResponsesCodec.nonEmpty(item?["encrypted_content"]?.stringValue)
                    let initParts = OpenAIResponsesCodec.extractReasoningSummaryParts(item)
                    slots[idx] = .thinking(id: itemID, text: "", summaryParts: initParts, encryptedContent: enc, sawDelta: false, lastSummaryIndex: 0)
                case "message":
                    slots[idx] = .text(text: "", sawDelta: false)
                default:
                    break
                }

            case "response.reasoning_summary_part.added":
                let idx = resolveIndex(v)
                let sIdx = v["summary_index"]?.intValue ?? 0
                if case .thinking(let id, let cur, let parts, let enc, let saw, let lastIdx)? = slots[idx],
                   sIdx > lastIdx, !cur.isEmpty, !cur.hasSuffix("\n") {
                    slots[idx] = .thinking(id: id, text: cur + "\n\n", summaryParts: parts, encryptedContent: enc, sawDelta: saw, lastSummaryIndex: sIdx)
                    deltas.append(.thinking("\n\n"))
                }

            case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
                let piece = v["delta"]?.stringValue ?? ""
                guard !piece.isEmpty else { break }
                let idx = resolveIndex(v)
                let sIdx = v["summary_index"]?.intValue ?? v["content_index"]?.intValue ?? 0
                let itemID = OpenAIResponsesCodec.nonEmpty(v["item_id"]?.stringValue)
                if case .thinking(let id, var cur, let parts, let enc, _, let lastIdx)? = slots[idx] {
                    if sIdx > lastIdx && !cur.isEmpty && !cur.hasSuffix("\n") {
                        cur += "\n\n"
                        deltas.append(.thinking("\n\n"))
                    }
                    slots[idx] = .thinking(id: id ?? itemID, text: cur + piece, summaryParts: parts, encryptedContent: enc, sawDelta: true, lastSummaryIndex: max(lastIdx, sIdx))
                } else {
                    slots[idx] = .thinking(id: itemID, text: piece, summaryParts: [], encryptedContent: nil, sawDelta: true, lastSummaryIndex: sIdx)
                }
                deltas.append(.thinking(piece))

            case "response.reasoning_summary_text.done", "response.reasoning_text.done":
                let full = v["text"]?.stringValue ?? ""
                guard !full.isEmpty else { break }
                let idx = resolveIndex(v)
                let itemID = OpenAIResponsesCodec.nonEmpty(v["item_id"]?.stringValue)
                if case .thinking(let id, let cur, var parts, let enc, let sawDelta, let lastIdx)? = slots[idx] {
                    if !parts.contains(full) { parts.append(full) }
                    if !sawDelta {
                        slots[idx] = .thinking(id: id ?? itemID, text: full, summaryParts: parts, encryptedContent: enc, sawDelta: true, lastSummaryIndex: lastIdx)
                        deltas.append(.thinking(full))
                    } else {
                        slots[idx] = .thinking(id: id ?? itemID, text: cur, summaryParts: parts, encryptedContent: enc, sawDelta: sawDelta, lastSummaryIndex: lastIdx)
                    }
                } else {
                    slots[idx] = .thinking(id: itemID, text: full, summaryParts: [full], encryptedContent: nil, sawDelta: true, lastSummaryIndex: 0)
                    deltas.append(.thinking(full))
                }

            case "response.output_text.delta", "response.refusal.delta":
                let piece = v["delta"]?.stringValue ?? ""
                guard !piece.isEmpty else { break }
                let idx = resolveIndex(v)
                if case .text(let cur, _)? = slots[idx] {
                    slots[idx] = .text(text: cur + piece, sawDelta: true)
                } else {
                    slots[idx] = .text(text: piece, sawDelta: true)
                }
                deltas.append(.text(piece))

            case "response.output_text.done", "response.refusal.done":
                let full = (v["text"] ?? v["refusal"])?.stringValue ?? ""
                guard !full.isEmpty else { break }
                let idx = resolveIndex(v)
                if case .text(_, let sawDelta)? = slots[idx] {
                    if !sawDelta {
                        slots[idx] = .text(text: full, sawDelta: true)
                        deltas.append(.text(full))
                    }
                } else {
                    slots[idx] = .text(text: full, sawDelta: true)
                    deltas.append(.text(full))
                }

            case "response.function_call_arguments.delta":
                let piece = v["delta"]?.stringValue ?? ""
                guard !piece.isEmpty else { break }
                let idx = resolveIndex(v)
                if case .tool(let callID, let name, let args, _, let emittedStart)? = slots[idx] {
                    if !emittedStart { deltas.append(.toolStart(id: callID, name: name)) }
                    slots[idx] = .tool(callID: callID, name: name, args: args + piece, sawDelta: true, emittedStart: true)
                    deltas.append(.toolInput(id: callID, partialJSON: piece))
                } else {
                    let callID = OpenAIResponsesCodec.nonEmpty(v["call_id"]?.stringValue)
                        ?? OpenAIResponsesCodec.nonEmpty(v["item_id"]?.stringValue)
                        ?? "call_\(idx)_\(UUID().uuidString.prefix(8))"
                    let name = v["name"]?.stringValue ?? ""
                    slots[idx] = .tool(callID: callID, name: name, args: piece, sawDelta: true, emittedStart: true)
                    deltas.append(.toolStart(id: callID, name: name))
                    deltas.append(.toolInput(id: callID, partialJSON: piece))
                }

            case "response.function_call_arguments.done":
                let fullArgs = v["arguments"]?.stringValue ?? ""
                let doneName = OpenAIResponsesCodec.nonEmpty(v["name"]?.stringValue)
                let idx = resolveIndex(v)
                if case .tool(let callID, let curName, let curArgs, let sawDelta, let emittedStart)? = slots[idx] {
                    let finalName = curName.isEmpty ? (doneName ?? "") : curName
                    if !emittedStart { deltas.append(.toolStart(id: callID, name: finalName)) }
                    let finalArgs: String
                    if !sawDelta && !fullArgs.isEmpty {
                        finalArgs = fullArgs
                        deltas.append(.toolInput(id: callID, partialJSON: fullArgs))
                    } else {
                        finalArgs = curArgs.isEmpty ? fullArgs : curArgs
                    }
                    slots[idx] = .tool(callID: callID, name: finalName, args: finalArgs, sawDelta: sawDelta || !fullArgs.isEmpty, emittedStart: true)
                } else if !fullArgs.isEmpty || doneName != nil {
                    let callID = OpenAIResponsesCodec.nonEmpty(v["call_id"]?.stringValue)
                        ?? OpenAIResponsesCodec.nonEmpty(v["item_id"]?.stringValue)
                        ?? "call_\(idx)_\(UUID().uuidString.prefix(8))"
                    let finalName = doneName ?? ""
                    slots[idx] = .tool(callID: callID, name: finalName, args: fullArgs, sawDelta: true, emittedStart: true)
                    deltas.append(.toolStart(id: callID, name: finalName))
                    if !fullArgs.isEmpty { deltas.append(.toolInput(id: callID, partialJSON: fullArgs)) }
                }

            case "response.output_item.done":
                let idx = resolveIndex(v)
                if let item = v["item"] {
                    backfillSlot(index: idx, item: item, deltas: &deltas)
                }

            case "response.completed", "response.incomplete":
                if let resp = v["response"] {
                    if let u = resp["usage"], !u.isNull {
                        usage = OpenAIResponsesCodec.parseUsage(u, fallback: usage)
                    }
                    if let s = resp["status"]?.stringValue { status = s }
                    if let r = resp["incomplete_details"]?["reason"]?.stringValue { incompleteReason = r }
                    for (i, item) in (resp["output"]?.arrayValue ?? []).enumerated() {
                        let itemID = OpenAIResponsesCodec.nonEmpty(item["id"]?.stringValue)
                        let idx = itemID.flatMap { itemIndexByID[$0] } ?? i
                        if let itemID { itemIndexByID[itemID] = idx }
                        backfillSlot(index: idx, item: item, deltas: &deltas)
                    }
                }
                if type == "response.incomplete" && status == nil { status = "incomplete" }
                done = true

            case "response.failed":
                let msg = v["response"]?["error"]?["message"]?.stringValue
                    ?? v["error"]?["message"]?.stringValue
                    ?? "Response failed"
                let code = v["response"]?["error"]?["code"]?.stringValue ?? v["error"]?["code"]?.stringValue
                if let code, !code.isEmpty, !msg.contains(code) { throw ProviderError.api("\(msg) (\(code))") }
                throw ProviderError.api(msg)

            case "error":
                let msg = v["error"]?["message"]?.stringValue
                    ?? v["message"]?.stringValue
                    ?? data
                throw ProviderError.api(msg)

            default:
                if let err = v["error"], !err.isNull {
                    throw ProviderError.api(err["message"]?.stringValue ?? err.jsonString())
                }
            }
            return deltas
        }

        private func backfillSlot(index idx: Int, item: JSONValue, deltas: inout [StreamDelta]) {
            switch item["type"]?.stringValue {
            case "reasoning":
                let r = OpenAIResponsesCodec.extractReasoningText(item)
                let itemID = OpenAIResponsesCodec.nonEmpty(item["id"]?.stringValue)
                let enc = OpenAIResponsesCodec.nonEmpty(item["encrypted_content"]?.stringValue)
                let parts = OpenAIResponsesCodec.extractReasoningSummaryParts(item)
                if case .thinking(let curID, let cur, let curParts, let curEnc, let sawDelta, let lastIdx)? = slots[idx] {
                    let finalID = itemID ?? curID
                    let finalEnc = enc ?? curEnc
                    let finalParts = !parts.isEmpty ? parts : curParts
                    if !sawDelta && cur.isEmpty && !r.isEmpty {
                        slots[idx] = .thinking(id: finalID, text: r, summaryParts: finalParts, encryptedContent: finalEnc, sawDelta: true, lastSummaryIndex: lastIdx)
                        deltas.append(.thinking(r))
                    } else {
                        slots[idx] = .thinking(id: finalID, text: cur, summaryParts: finalParts, encryptedContent: finalEnc, sawDelta: sawDelta, lastSummaryIndex: lastIdx)
                    }
                } else if !r.isEmpty || enc != nil {
                    slots[idx] = .thinking(id: itemID, text: r, summaryParts: parts, encryptedContent: enc, sawDelta: !r.isEmpty, lastSummaryIndex: 0)
                    if !r.isEmpty { deltas.append(.thinking(r)) }
                }
            case "message":
                let t = OpenAIResponsesCodec.extractMessageText(item)
                guard !t.isEmpty else { return }
                if case .text(let cur, let sawDelta)? = slots[idx] {
                    if !sawDelta && cur.isEmpty {
                        slots[idx] = .text(text: t, sawDelta: true)
                        deltas.append(.text(t))
                    }
                } else {
                    slots[idx] = .text(text: t, sawDelta: true)
                    deltas.append(.text(t))
                }
            case "function_call":
                let itemCallID = OpenAIResponsesCodec.nonEmpty(item["call_id"]?.stringValue)
                    ?? OpenAIResponsesCodec.nonEmpty(item["id"]?.stringValue)
                let itemName = OpenAIResponsesCodec.nonEmpty(item["name"]?.stringValue)
                let itemArgs = item["arguments"]?.stringValue ?? ""
                if case .tool(let curID, let curName, let curArgs, let sawDelta, let emittedStart)? = slots[idx] {
                    let finalID = itemCallID ?? curID
                    let finalName = curName.isEmpty ? (itemName ?? "") : curName
                    if !emittedStart { deltas.append(.toolStart(id: finalID, name: finalName)) }
                    let finalArgs: String
                    if !sawDelta && curArgs.isEmpty && !itemArgs.isEmpty {
                        finalArgs = itemArgs
                        deltas.append(.toolInput(id: finalID, partialJSON: itemArgs))
                    } else {
                        finalArgs = curArgs.isEmpty ? itemArgs : curArgs
                    }
                    slots[idx] = .tool(callID: finalID, name: finalName, args: finalArgs, sawDelta: sawDelta || !itemArgs.isEmpty, emittedStart: true)
                } else {
                    let finalID = itemCallID ?? "call_\(idx)_\(UUID().uuidString.prefix(8))"
                    let finalName = itemName ?? ""
                    slots[idx] = .tool(callID: finalID, name: finalName, args: itemArgs, sawDelta: true, emittedStart: true)
                    deltas.append(.toolStart(id: finalID, name: finalName))
                    if !itemArgs.isEmpty { deltas.append(.toolInput(id: finalID, partialJSON: itemArgs)) }
                }
            default:
                break
            }
        }

        func finishResponse() -> ModelResponse {
            var blocks: [ContentBlock] = []
            for key in slots.keys.sorted() {
                switch slots[key]! {
                case .thinking(let id, let t, let parts, let enc, _, _):
                    if !t.isEmpty { blocks.append(.thinking(t)) }
                    if let enc, !enc.isEmpty {
                        let finalSummary = !parts.isEmpty ? parts : (t.isEmpty ? [] : t.components(separatedBy: "\n\n"))
                        blocks.append(.reasoning(id: id, summary: finalSummary, encryptedContent: enc))
                    }
                case .text(let t, _):
                    if !t.isEmpty { blocks.append(.text(t)) }
                case .tool(let callID, let name, let args, _, _):
                    blocks.append(.toolUse(id: callID, name: name, input: OpenAICodec.parseArguments(.string(args))))
                }
            }
            let hasTools = blocks.contains { $0.isToolUse }
            return ModelResponse(blocks: blocks,
                                 stopReason: OpenAIResponsesCodec.mapStop(status: status, incompleteReason: incompleteReason, hasTools: hasTools),
                                 usage: usage)
        }
    }
}
