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
        return t.contains("max_tokens") || t.contains("max_completion_tokens") || t.contains("max_output_tokens")
    }

    /// True when a third-party Anthropic-compatible proxy rejects `cache_control` blocks.
    var isUnsupportedCacheControl: Bool {
        let text: String
        switch self {
        case .http(let status, let b) where status == 400 || status == 422: text = b
        case .api(let s): text = s
        default: return false
        }
        return text.lowercased().contains("cache_control")
    }

    /// True when an OpenAI-compatible gateway rejects `stream_options` / `include_usage`.
    var isUnsupportedStreamOptions: Bool {
        let text: String
        switch self {
        case .http(let status, let b) where status == 400 || status == 422: text = b
        case .api(let s): text = s
        default: return false
        }
        let t = text.lowercased()
        return t.contains("stream_options") || t.contains("include_usage")
    }

    /// True when a third-party Responses gateway rejects `include: ["reasoning.encrypted_content"]`.
    var isUnsupportedResponsesInclude: Bool {
        let text: String
        switch self {
        case .http(let status, let b) where status == 400 || status == 422: text = b
        case .api(let s): text = s
        default: return false
        }
        let t = text.lowercased()
        if t.contains("encrypted_content") { return true }
        return t.contains("include") && (t.contains("unknown") || t.contains("unsupported") || t.contains("invalid") || t.contains("unrecognized") || t.contains("not supported") || t.contains("not allowed"))
    }
}

typealias DeltaHandler = @MainActor (StreamDelta) -> Void

@MainActor
protocol ModelProvider: AnyObject {
    var label: String { get }
    func complete(_ request: ModelRequest, onDelta: DeltaHandler?) async throws -> ModelResponse
}

/// Real HTTP provider for both wire formats, with SSE streaming and transient-failure backoff retry.
@MainActor
final class HTTPModelProvider: ModelProvider {
    private struct TransientHTTPError: Error {
        let status: Int
        let body: String
        let retryAfter: TimeInterval?
    }

    let profile: ProviderProfile
    /// API key, or (ChatGPT login) the current OAuth access token. Never logged.
    var apiKey: String
    let session: URLSession
    /// ChatGPT login: returns a valid access token (true = force a refresh, used after a 401).
    var accessTokenProvider: ((_ forceRefresh: Bool) async throws -> String)?
    var maxRetries: Int = 3
    var baseRetryDelay: TimeInterval = 1.0
    var maxRetryDelay: TimeInterval = 30.0
    var useJitter: Bool = true
    var onRetry: (@MainActor (_ attempt: Int, _ delay: TimeInterval, _ reason: String) -> Void)?
    var sleeper: (TimeInterval) async throws -> Void = { secs in
        try await Task.sleep(nanoseconds: UInt64(max(0, secs) * 1_000_000_000))
    }
    private var useAnthropicCacheControl: Bool = true
    private var useOpenAIStreamUsage: Bool = true
    private var useResponsesEncryptedReasoning: Bool = true

    init(profile: ProviderProfile, apiKey: String, session: URLSession = .shared) {
        self.profile = profile
        self.apiKey = apiKey
        self.session = session
    }

    var label: String { "\(profile.name) · \(profile.model)" }

    func buildURLRequest(_ request: ModelRequest, stream: Bool, anthropicCacheControl: Bool = true, openAIStreamUsage: Bool = true, responsesEncryptedReasoning: Bool = true) throws -> URLRequest {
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
            body = OpenAICodec.encodeRequest(request, profile: profile, stream: stream, includeStreamUsage: openAIStreamUsage)
        case .openAIResponses, .chatGPT:
            if !apiKey.isEmpty { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
            body = OpenAIResponsesCodec.encodeRequest(request, profile: profile, stream: stream, includeEncryptedReasoning: responsesEncryptedReasoning)
        case .anthropic:
            if !apiKey.isEmpty { req.setValue(apiKey, forHTTPHeaderField: "x-api-key") }
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body = AnthropicCodec.encodeRequest(request, profile: profile, stream: stream, cacheControl: anthropicCacheControl)
        }
        if stream { req.setValue("text/event-stream", forHTTPHeaderField: "Accept") }
        for (k, v) in profile.extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body.jsonData()
        return req
    }

    func complete(_ request: ModelRequest, onDelta: DeltaHandler?) async throws -> ModelResponse {
        do {
            return try await completeWithCacheFallback(request, onDelta: onDelta)
        } catch let err as ProviderError
            where profile.kind == .anthropic && request.maxTokens == nil && profile.maxTokens == nil && err.isInvalidMaxTokens {
            // Anthropic requires `max_tokens`; if an older/compatible model caps below 32k, step down automatically.
            let initial = ProviderProfile.defaultAnthropicMaxTokens(model: profile.model)
            for fallback in [8192, 4096] where fallback < initial {
                var retry = request
                retry.maxTokens = fallback
                do { return try await completeWithCacheFallback(retry, onDelta: onDelta) }
                catch let retryErr as ProviderError where retryErr.isInvalidMaxTokens { continue }
            }
            throw err
        }
    }

    private func completeWithCacheFallback(_ request: ModelRequest, onDelta: DeltaHandler?) async throws -> ModelResponse {
        do {
            return try await completeWithRetry(request, onDelta: onDelta)
        } catch let err as ProviderError where profile.kind == .anthropic && useAnthropicCacheControl && err.isUnsupportedCacheControl {
            useAnthropicCacheControl = false
            return try await completeWithRetry(request, onDelta: onDelta)
        } catch let err as ProviderError where profile.kind == .openAICompatible && useOpenAIStreamUsage && err.isUnsupportedStreamOptions {
            useOpenAIStreamUsage = false
            return try await completeWithRetry(request, onDelta: onDelta)
        } catch let err as ProviderError where profile.kind.usesResponsesAPI && useResponsesEncryptedReasoning && err.isUnsupportedResponsesInclude {
            useResponsesEncryptedReasoning = false
            return try await completeWithRetry(request, onDelta: onDelta)
        }
    }

    private func completeWithRetry(_ request: ModelRequest, onDelta: DeltaHandler?) async throws -> ModelResponse {
        var attempt = 0
        var forcedTokenRefresh = false
        while true {
            try Task.checkCancellation()
            do {
                return try await completeOnce(request, onDelta: onDelta)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                    throw error
                }
                if profile.kind == .chatGPT, !forcedTokenRefresh, let tokenProvider = accessTokenProvider,
                   case ProviderError.http(let status, _) = error, status == 401 {
                    // Access token rejected: refresh once and retry.
                    forcedTokenRefresh = true
                    apiKey = try await tokenProvider(true)
                    continue
                }
                let normalizedError: Error
                let retryInfo: (reason: String, retryAfter: TimeInterval?)?
                if let transient = error as? TransientHTTPError {
                    normalizedError = ProviderError.http(status: transient.status, body: transient.body)
                    retryInfo = (reason: "HTTP \(transient.status)", retryAfter: transient.retryAfter)
                } else {
                    normalizedError = error
                    retryInfo = Self.retryClassification(for: error)
                }
                if profile.kind == .chatGPT, let hint = Self.chatGPTPlanHint(normalizedError), !hint.retry {
                    throw ProviderError.api(hint.message)
                }
                guard attempt < maxRetries, let info = retryInfo else {
                    throw normalizedError
                }
                attempt += 1
                let delay = computeRetryDelay(attempt: attempt, retryAfter: info.retryAfter)
                onRetry?(attempt, delay, info.reason)
                try await sleeper(delay)
            }
        }
    }

    private func computeRetryDelay(attempt: Int, retryAfter: TimeInterval?) -> TimeInterval {
        if let serverDelay = retryAfter, serverDelay > 0 {
            return min(maxRetryDelay, max(0.05, serverDelay))
        }
        let exp = baseRetryDelay * pow(2.0, Double(max(0, attempt - 1)))
        let clamped = min(maxRetryDelay, max(0.05, exp))
        return useJitter ? clamped * Double.random(in: 0.85...1.15) : clamped
    }

    static func isRetryableHTTPStatus(_ status: Int) -> Bool {
        status == 408 || status == 409 || status == 425 || status == 429 || (500...599).contains(status)
    }

    static func parseRetryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
        if let msStr = response.value(forHTTPHeaderField: "retry-after-ms")?.trimmingCharacters(in: .whitespacesAndNewlines),
           let ms = Double(msStr), ms > 0 {
            return ms / 1000.0
        }
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        if let secs = Double(raw), secs >= 0 { return secs }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = df.date(from: raw) {
            let delta = date.timeIntervalSinceNow
            return delta > 0 ? delta : 0
        }
        return nil
    }

    private static func retryClassification(for error: Error) -> (reason: String, retryAfter: TimeInterval?)? {
        if let providerErr = error as? ProviderError {
            switch providerErr {
            case .http(let status, _) where isRetryableHTTPStatus(status):
                return ("HTTP \(status)", nil)
            case .api(let msg):
                let lower = msg.lowercased()
                if ["overloaded", "rate limit", "rate_limit", "temporarily unavailable", "server_error", "too many requests"].contains(where: { lower.contains($0) }) {
                    return ("接口繁忙", nil)
                }
                return nil
            default:
                return nil
            }
        }
        if let urlErr = error as? URLError {
            let transientCodes: Set<URLError.Code> = [
                .timedOut, .networkConnectionLost, .notConnectedToInternet,
                .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                .resourceUnavailable, .secureConnectionFailed,
                .internationalRoamingOff, .callIsActive, .dataNotAllowed,
            ]
            if transientCodes.contains(urlErr.code) {
                return ("网络波动 (\(urlErr.code.rawValue))", nil)
            }
        }
        return nil
    }

    private static func chatGPTPlanHint(_ error: Error) -> (message: String, retry: Bool)? {
        switch error as? ProviderError {
        case .http(_, let body)?: return ChatGPTOAuth.planErrorHint(body)
        case .api(let msg)?: return ChatGPTOAuth.planErrorHint(msg)
        default: return nil
        }
    }

    private func completeOnce(_ request: ModelRequest, onDelta: DeltaHandler?) async throws -> ModelResponse {
        if profile.kind == .chatGPT {
            guard let tokenProvider = accessTokenProvider else { throw ChatGPTAuthError.notSignedIn }
            apiKey = try await tokenProvider(false)
        }
        // ChatGPT plan usage requires stream: true on every request.
        let stream = profile.kind == .chatGPT ? true : profile.stream
        let urlRequest = try buildURLRequest(request, stream: stream, anthropicCacheControl: useAnthropicCacheControl,
                                             openAIStreamUsage: useOpenAIStreamUsage, responsesEncryptedReasoning: useResponsesEncryptedReasoning)
        if !stream {
            let (data, response) = try await session.data(for: urlRequest)
            try Self.check(response, body: data)
            return try decodeWhole(data)
        }
        let requestToken = apiKey
        let (bytes, response) = try await session.bytes(for: urlRequest)
        if profile.kind == .chatGPT, let http = response as? HTTPURLResponse {
            ChatGPTQuotaStore.shared.receive(http, id: profile.id, token: requestToken)
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            var data = Data()
            for try await b in bytes { data.append(b); if data.count > 64_000 { break } }
            let bodyText = String(decoding: data, as: UTF8.self)
            if Self.isRetryableHTTPStatus(http.statusCode) {
                throw TransientHTTPError(status: http.statusCode, body: bodyText, retryAfter: Self.parseRetryAfter(http))
            }
            throw ProviderError.http(status: http.statusCode, body: bodyText)
        }
        var parser = SSELineParser()
        let openAI = OpenAICodec.StreamAccumulator()
        let openAIResponses = OpenAIResponsesCodec.StreamAccumulator()
        let anthropic = AnthropicCodec.StreamAccumulator()
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard let ev = parser.feed(line: line) else { continue }
            let deltas: [StreamDelta]
            let streamDone: Bool
            switch profile.kind {
            case .openAICompatible:
                deltas = try openAI.consume(ev.data)
                streamDone = openAI.done
            case .openAIResponses, .chatGPT:
                deltas = try openAIResponses.consume(event: ev.event, data: ev.data)
                streamDone = openAIResponses.done
            case .anthropic:
                deltas = try anthropic.consume(event: ev.event, data: ev.data)
                streamDone = anthropic.done
            }
            if let onDelta { for d in deltas { onDelta(d) } }
            if streamDone { break }
        }
        if !parser.sawSSE, !parser.nonSSELines.isEmpty {
            // Server ignored "stream": decode the plain JSON body instead.
            return try decodeWhole(Data(parser.nonSSELines.joined(separator: "\n").utf8))
        }
        switch profile.kind {
        case .openAICompatible: return openAI.finishResponse()
        case .openAIResponses, .chatGPT: return openAIResponses.finishResponse()
        case .anthropic: return anthropic.finishResponse()
        }
    }

    private func decodeWhole(_ data: Data) throws -> ModelResponse {
        switch profile.kind {
        case .openAICompatible: return try OpenAICodec.decodeResponse(data)
        case .openAIResponses, .chatGPT: return try OpenAIResponsesCodec.decodeResponse(data)
        case .anthropic: return try AnthropicCodec.decodeResponse(data)
        }
    }

    static func check(_ response: URLResponse, body: Data) throws {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let bodyText = String(decoding: body, as: UTF8.self)
            if isRetryableHTTPStatus(http.statusCode) {
                throw TransientHTTPError(status: http.statusCode, body: bodyText, retryAfter: parseRetryAfter(http))
            }
            throw ProviderError.http(status: http.statusCode, body: bodyText)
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
    var providerDisplayName: String {
        (self as? HTTPModelProvider)?.profile.name ?? label
    }

    var modelIdentifier: String {
        (self as? HTTPModelProvider)?.profile.model ?? label
    }

    /// One-shot tool-free completion returning both response text and token usage.
    func askWithUsage(system: String, prompt: String, maxTokens: Int = 2000) async throws -> (text: String, usage: TokenUsage) {
        let r = try await complete(ModelRequest(system: system, messages: [.user(prompt)], tools: [], maxTokens: maxTokens, temperature: nil), onDelta: nil)
        return (r.text, r.usage)
    }

    /// One-shot tool-free completion returning the full response (text, usage and stop reason).
    func askDetailed(system: String, prompt: String, maxTokens: Int = 2000) async throws -> ModelResponse {
        try await complete(ModelRequest(system: system, messages: [.user(prompt)], tools: [], maxTokens: maxTokens, temperature: nil), onDelta: nil)
    }

    /// One-shot tool-free completion used by memory, compaction and the evaluator.
    func ask(system: String, prompt: String, maxTokens: Int = 2000) async throws -> String {
        try await askWithUsage(system: system, prompt: prompt, maxTokens: maxTokens).text
    }
}
