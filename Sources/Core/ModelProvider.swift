import Foundation

enum ProviderError: Error, LocalizedError, Equatable {
    case notConfigured(String)
    case http(status: Int, body: String)
    case api(String)
    case decoding(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .notConfigured(let s): return "模型未配置：\(s)"
        case .http(let status, let body): return "HTTP \(status)：\(body.prefix(800))"
        case .api(let s): return "接口错误：\(s)"
        case .decoding(let s): return "解析失败：\(s)"
        case .cancelled: return "已取消"
        }
    }

    /// True when the provider rejected the request because the prompt is too long.
    var isPromptTooLong: Bool {
        let text: String
        switch self {
        case .http(_, let b): text = b
        case .api(let s): text = s
        default: return false
        }
        let t = text.lowercased()
        return ["context_length_exceeded", "prompt is too long", "maximum context length", "context length",
                "too many tokens", "input is too long", "context window", "超出", "too long"].contains { t.contains($0) }
    }

    /// True when an endpoint rejected `max_tokens` / `max_completion_tokens` for exceeding the model's output limit.
    var isInvalidMaxTokens: Bool {
        let text: String
        switch self {
        case .http(let status, let b) where status == 400 || status == 422: text = b
        case .api(let s): text = s
        default: return false
        }
        let t = text.lowercased()
        return t.contains("max_tokens") || t.contains("max_completion_tokens")
    }
}

typealias DeltaHandler = @MainActor (StreamDelta) -> Void

@MainActor
protocol ModelProvider: AnyObject {
    var label: String { get }
    func complete(_ request: ModelRequest, onDelta: DeltaHandler?) async throws -> ModelResponse
}

/// Real HTTP provider for both wire formats, with SSE streaming.
@MainActor
final class HTTPModelProvider: ModelProvider {
    let profile: ProviderProfile
    let apiKey: String
    let session: URLSession

    init(profile: ProviderProfile, apiKey: String, session: URLSession = .shared) {
        self.profile = profile
        self.apiKey = apiKey
        self.session = session
    }

    var label: String { "\(profile.name) · \(profile.model)" }

    func buildURLRequest(_ request: ModelRequest, stream: Bool) throws -> URLRequest {
        guard let url = profile.endpointURL else { throw ProviderError.notConfigured("地址无效：\(profile.baseURL)") }
        guard !profile.model.isEmpty else { throw ProviderError.notConfigured("没有填写模型名") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 600
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var request = request
        if !profile.acceptsImages { request.messages = request.messages.map { $0.replacingImagesWithPlaceholders() } }
        let body: JSONValue
        switch profile.kind {
        case .openAICompatible:
            if !apiKey.isEmpty { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
            body = OpenAICodec.encodeRequest(request, profile: profile, stream: stream)
        case .anthropic:
            if !apiKey.isEmpty { req.setValue(apiKey, forHTTPHeaderField: "x-api-key") }
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body = AnthropicCodec.encodeRequest(request, profile: profile, stream: stream)
        }
        if stream { req.setValue("text/event-stream", forHTTPHeaderField: "Accept") }
        for (k, v) in profile.extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body.jsonData()
        return req
    }

    func complete(_ request: ModelRequest, onDelta: DeltaHandler?) async throws -> ModelResponse {
        do {
            return try await completeOnce(request, onDelta: onDelta)
        } catch let err as ProviderError
            where profile.kind == .anthropic && request.maxTokens == nil && profile.maxTokens == nil && err.isInvalidMaxTokens {
            // Anthropic requires `max_tokens`; if an older/compatible model caps below 32k, step down automatically.
            let initial = ProviderProfile.defaultAnthropicMaxTokens(model: profile.model)
            for fallback in [8192, 4096] where fallback < initial {
                var retry = request
                retry.maxTokens = fallback
                do { return try await completeOnce(retry, onDelta: onDelta) }
                catch let retryErr as ProviderError where retryErr.isInvalidMaxTokens { continue }
            }
            throw err
        }
    }

    private func completeOnce(_ request: ModelRequest, onDelta: DeltaHandler?) async throws -> ModelResponse {
        let stream = profile.stream
        let urlRequest = try buildURLRequest(request, stream: stream)
        if !stream {
            let (data, response) = try await session.data(for: urlRequest)
            try Self.check(response, body: data)
            return try decodeWhole(data)
        }
        let (bytes, response) = try await session.bytes(for: urlRequest)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            var data = Data()
            for try await b in bytes { data.append(b); if data.count > 64_000 { break } }
            throw ProviderError.http(status: http.statusCode, body: String(decoding: data, as: UTF8.self))
        }
        var parser = SSELineParser()
        let openAI = OpenAICodec.StreamAccumulator()
        let anthropic = AnthropicCodec.StreamAccumulator()
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard let ev = parser.feed(line: line) else { continue }
            let deltas: [StreamDelta]
            switch profile.kind {
            case .openAICompatible: deltas = try openAI.consume(ev.data)
            case .anthropic: deltas = try anthropic.consume(event: ev.event, data: ev.data)
            }
            if let onDelta { for d in deltas { onDelta(d) } }
            if (profile.kind == .openAICompatible && openAI.done) || (profile.kind == .anthropic && anthropic.done) { break }
        }
        if !parser.sawSSE, !parser.nonSSELines.isEmpty {
            // Server ignored "stream": decode the plain JSON body instead.
            return try decodeWhole(Data(parser.nonSSELines.joined(separator: "\n").utf8))
        }
        switch profile.kind {
        case .openAICompatible: return openAI.finishResponse()
        case .anthropic: return anthropic.finishResponse()
        }
    }

    private func decodeWhole(_ data: Data) throws -> ModelResponse {
        switch profile.kind {
        case .openAICompatible: return try OpenAICodec.decodeResponse(data)
        case .anthropic: return try AnthropicCodec.decodeResponse(data)
        }
    }

    static func check(_ response: URLResponse, body: Data) throws {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ProviderError.http(status: http.statusCode, body: String(decoding: body, as: UTF8.self))
        }
    }
}

/// Scripted provider for tests and offline demos.
@MainActor
final class MockProvider: ModelProvider {
    typealias Script = (ModelRequest) throws -> ModelResponse
    var label: String = "Mock"
    var responses: [ModelResponse] = []
    var handler: Script?
    private(set) var requests: [ModelRequest] = []

    init(responses: [ModelResponse] = [], handler: Script? = nil) {
        self.responses = responses
        self.handler = handler
    }

    func complete(_ request: ModelRequest, onDelta: DeltaHandler?) async throws -> ModelResponse {
        requests.append(request)
        let r: ModelResponse
        if let handler { r = try handler(request) }
        else if !responses.isEmpty { r = responses.removeFirst() }
        else { r = ModelResponse(blocks: [.text("(mock: no more responses)")], stopReason: .endTurn, usage: TokenUsage()) }
        if let onDelta { for b in r.blocks { if case .text(let t) = b { onDelta(.text(t)) } } }
        return r
    }

    static func text(_ t: String) -> ModelResponse { ModelResponse(blocks: [.text(t)], stopReason: .endTurn, usage: TokenUsage(input: 10, output: 5)) }
    static func tool(_ name: String, _ input: JSONValue, id: String = "call_\(UUID().uuidString.prefix(6))", text: String? = nil) -> ModelResponse {
        var blocks: [ContentBlock] = []
        if let text { blocks.append(.text(text)) }
        blocks.append(.toolUse(id: id, name: name, input: input))
        return ModelResponse(blocks: blocks, stopReason: .toolUse, usage: TokenUsage(input: 10, output: 5))
    }
}

extension ModelProvider {
    /// One-shot tool-free completion used by memory, compaction, evaluator and workflows.
    func ask(system: String, prompt: String, maxTokens: Int = 2000) async throws -> String {
        let r = try await complete(ModelRequest(system: system, messages: [.user(prompt)], tools: [], maxTokens: maxTokens, temperature: nil), onDelta: nil)
        return r.text
    }
}
