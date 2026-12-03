import Foundation

public enum APIProtocolStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case openAICompatible = "openai"
    case anthropicCompatible = "anthropic"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openAICompatible:
            return "OpenAI 兼容 API (/v1/chat/completions)"
        case .anthropicCompatible:
            return "Anthropic / Claude Code 兼容 API (/v1/messages)"
        }
    }
}

public enum CompatibleAPIEngineError: Error, LocalizedError {
    case invalidBaseURL(String)
    case missingModelName
    case httpError(Int, String)
    case emptyResponse

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL(let raw):
            return "无效的 API Base URL：\(raw)"
        case .missingModelName:
            return "请填写 API 模型名称（例如 axis_model）"
        case .httpError(let status, let detail):
            return "API 请求失败（HTTP \(status)）：\(detail)"
        case .emptyResponse:
            return "API 未返回有效文本内容"
        }
    }
}

/// 纯原生 URLSession 实现的通用大模型 API 引擎：
/// - 同时兼容 **OpenAI Chat Completions API**（本地 LM Studio / llama.cpp / vLLM / OpenAI / DeepSeek / 智谱等）
/// - 与 **Anthropic / Claude Code Messages API**（`ANTHROPIC_BASE_URL` / `ANTHROPIC_AUTH_TOKEN` / `ANTHROPIC_MODEL`）
/// - 支持 SSE 流式增量输出与普通 JSON 响应自动兼容，支持秒级任务取消
public struct CompatibleAPILLMEngine: LLMEngine, Sendable {
    public let style: APIProtocolStyle
    public let baseURL: String
    public let apiKey: String
    public let modelName: String
    public let enableThinking: Bool
    public let contextWindowChars: Int = 96_000

    public init(
        style: APIProtocolStyle,
        baseURL: String,
        apiKey: String,
        modelName: String,
        enableThinking: Bool = false
    ) {
        self.style = style
        self.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.modelName = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.enableThinking = enableThinking
    }

    public var displayName: String {
        let proto = style == .anthropicCompatible ? "ClaudeAPI" : "OpenAI-API"
        let thinkTag = enableThinking ? " · Think" : ""
        return "\(proto): \(modelName.isEmpty ? "未指定模型" : modelName)\(thinkTag)"
    }

    // MARK: - Smart Endpoint Resolution

    /// 智能拼接请求端点，兼容用户填写 `http://127.0.0.1:1234`、`http://127.0.0.1:1234/v1` 或完整端点 URL
    public static func resolveEndpointURL(baseURL: String, style: APIProtocolStyle) throws -> URL {
        var cleaned = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        guard !cleaned.isEmpty,
              let parsed = URL(string: cleaned),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              parsed.host != nil else {
            throw CompatibleAPIEngineError.invalidBaseURL(baseURL)
        }

        let path = parsed.path
        switch style {
        case .openAICompatible:
            if path.hasSuffix("/chat/completions") {
                return parsed
            }
            // 若路径已带版本号后缀（如 /v1、/v4、/api/paas/v4），直接追加 /chat/completions
            if path.range(of: #"/v\d+$"#, options: .regularExpression) != nil {
                guard let url = URL(string: cleaned + "/chat/completions") else {
                    throw CompatibleAPIEngineError.invalidBaseURL(baseURL)
                }
                return url
            }
            guard let url = URL(string: cleaned + "/v1/chat/completions") else {
                throw CompatibleAPIEngineError.invalidBaseURL(baseURL)
            }
            return url

        case .anthropicCompatible:
            if path.hasSuffix("/messages") {
                return parsed
            }
            if path.hasSuffix("/v1") {
                guard let url = URL(string: cleaned + "/messages") else {
                    throw CompatibleAPIEngineError.invalidBaseURL(baseURL)
                }
                return url
            }
            guard let url = URL(string: cleaned + "/v1/messages") else {
                throw CompatibleAPIEngineError.invalidBaseURL(baseURL)
            }
            return url
        }
    }

    public static func resolveModelsURL(baseURL: String) throws -> URL {
        var cleaned = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        if cleaned.hasSuffix("/chat/completions") {
            cleaned = String(cleaned.dropLast("/chat/completions".count))
        } else if cleaned.hasSuffix("/messages") {
            cleaned = String(cleaned.dropLast("/messages".count))
        }
        guard !cleaned.isEmpty,
              let parsed = URL(string: cleaned),
              parsed.host != nil else {
            throw CompatibleAPIEngineError.invalidBaseURL(baseURL)
        }
        if parsed.path.range(of: #"/v\d+$"#, options: .regularExpression) != nil {
            guard let url = URL(string: cleaned + "/models") else {
                throw CompatibleAPIEngineError.invalidBaseURL(baseURL)
            }
            return url
        }
        guard let url = URL(string: cleaned + "/v1/models") else {
            throw CompatibleAPIEngineError.invalidBaseURL(baseURL)
        }
        return url
    }

    // MARK: - Model Discovery & Connectivity Check

    /// 从 `/v1/models` 自动拉取服务端可用模型列表（兼容本地 LM Studio / vLLM / OpenAI 网关）
    public static func fetchAvailableModels(baseURL: String, apiKey: String) async throws -> [String] {
        let url = try resolveModelsURL(baseURL: baseURL)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 10
        applyAuthHeaders(to: &req, apiKey: apiKey, style: .openAICompatible)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw CompatibleAPIEngineError.httpError(-1, "无 HTTP 响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data.prefix(240), encoding: .utf8) ?? ""
            throw CompatibleAPIEngineError.httpError(http.statusCode, body)
        }

        struct ModelItem: Decodable { let id: String }
        struct ModelsList: Decodable { let data: [ModelItem]? }
        let decoded = try JSONDecoder().decode(ModelsList.self, from: data)
        return (decoded.data ?? []).map(\.id)
    }

    /// 发送极短连通性探测请求并返回耗时说明
    public func testConnection() async throws -> String {
        let started = Date()
        let reply = try await generate(
            request: LLMGenerationRequest(
                systemPrompt: enableThinking
                    ? "You are a helpful assistant."
                    : "You are a concise assistant. Answer directly without lengthy reasoning.",
                userPrompt: "Reply with OK only.",
                maxTokens: 256,
                temperature: 0.0
            ),
            onToken: nil
        )
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        let preview = MeetingPromptBuilder.stripThinkingAndCodeFence(reply)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(40)
        let thinkDesc = enableThinking ? "Think开启" : "Think关闭"
        return "连接成功（\(ms) ms · \(thinkDesc)）· 模型返回：\(preview.isEmpty ? "OK" : String(preview))"
    }

    // MARK: - LLMEngine Conformance

    public func generate(
        request: LLMGenerationRequest,
        onToken: (@Sendable (String) -> Void)?
    ) async throws -> String {
        try Task.checkCancellation()
        guard !modelName.isEmpty else {
            throw CompatibleAPIEngineError.missingModelName
        }

        let endpoint = try Self.resolveEndpointURL(baseURL: baseURL, style: style)
        do {
            return try await executeGeneration(
                endpoint: endpoint,
                request: request,
                includeThinkingControl: true,
                onToken: onToken
            )
        } catch let CompatibleAPIEngineError.httpError(status, detail)
            where (status == 400 || status == 422) && Self.shouldFallbackWithoutThinkingControl(detail: detail) {
            // 若目标云端模型不支持思考控制扩展字段（如部分非推理模型报错未知字段），自动剥离扩展字段无缝重试一次
            try Task.checkCancellation()
            return try await executeGeneration(
                endpoint: endpoint,
                request: request,
                includeThinkingControl: false,
                onToken: onToken
            )
        }
    }

    private func executeGeneration(
        endpoint: URL,
        request: LLMGenerationRequest,
        includeThinkingControl: Bool,
        onToken: (@Sendable (String) -> Void)?
    ) async throws -> String {
        var urlRequest = URLRequest(url: endpoint)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 300
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream, application/json", forHTTPHeaderField: "Accept")
        Self.applyAuthHeaders(to: &urlRequest, apiKey: apiKey, style: style)

        let useStream = (onToken != nil)
        urlRequest.httpBody = try buildRequestBody(
            request: request,
            stream: useStream,
            includeThinkingControl: includeThinkingControl
        )

        if useStream {
            return try await performStreamingRequest(urlRequest, onToken: onToken)
        } else {
            return try await performSingleRequest(urlRequest)
        }
    }

    private static func shouldFallbackWithoutThinkingControl(detail: String) -> Bool {
        let lower = detail.lowercased()
        let keywords = [
            "thinking",
            "enable_thinking",
            "chat_template_kwargs",
            "reasoning_effort",
            "unrecognized",
            "unknown",
            "extra_forbidden",
            "additional properties"
        ]
        return keywords.contains { lower.contains($0) }
    }

    public func unload() async {}

    // MARK: - Request Builders & Response Parsers

    private static func applyAuthHeaders(
        to request: inout URLRequest,
        apiKey: String,
        style: APIProtocolStyle
    ) {
        let token = apiKey.isEmpty ? "dummy" : apiKey
        switch style {
        case .openAICompatible:
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        case .anthropicCompatible:
            // 同时携带 x-api-key 与 Authorization Bearer，兼容官方 Anthropic、Claude Code 网关及本地代理
            request.setValue(token, forHTTPHeaderField: "x-api-key")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }
    }

    private func buildRequestBody(
        request: LLMGenerationRequest,
        stream: Bool,
        includeThinkingControl: Bool
    ) throws -> Data {
        let payload = Self.buildRequestPayload(
            style: style,
            baseURL: baseURL,
            modelName: modelName,
            request: request,
            stream: stream,
            enableThinking: enableThinking,
            includeThinkingControl: includeThinkingControl
        )
        return try JSONSerialization.data(withJSONObject: payload)
    }

    /// 构造协议感知的请求 JSON 字典（支持开启/关闭深度思考 Think，兼容本地 127.0.0.1:1234、Anthropic、OpenAI、vLLM、SGLang、智谱等）
    public static func buildRequestPayload(
        style: APIProtocolStyle,
        baseURL: String,
        modelName: String,
        request: LLMGenerationRequest,
        stream: Bool,
        enableThinking: Bool,
        includeThinkingControl: Bool = true
    ) -> [String: Any] {
        let host = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() ?? ""
        let trimmedSystem = request.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)

        switch style {
        case .openAICompatible:
            var messages: [[String: String]] = []
            if !trimmedSystem.isEmpty {
                messages.append(["role": "system", "content": request.systemPrompt])
            }
            messages.append(["role": "user", "content": request.userPrompt])

            let effectiveMaxTokens: Int
            if enableThinking && includeThinkingControl {
                effectiveMaxTokens = max(request.maxTokens >= 500 ? max(request.maxTokens * 2, 4096) : request.maxTokens, 1536)
            } else {
                effectiveMaxTokens = request.maxTokens
            }

            var payload: [String: Any] = [
                "model": modelName,
                "messages": messages,
                "max_tokens": effectiveMaxTokens,
                "temperature": request.temperature,
                "stream": stream
            ]

            if includeThinkingControl {
                if host == "api.openai.com" {
                    if enableThinking {
                        payload["reasoning_effort"] = "medium"
                    }
                } else if host.contains("bigmodel.cn") {
                    payload["thinking"] = ["type": enableThinking ? "enabled" : "disabled"]
                } else {
                    // 兼容本地 127.0.0.1:1234 (splash / llama.cpp / LM Studio / vLLM / SGLang / Ollama) 及 Qwen / DeepSeek 兼容网关
                    payload["enable_thinking"] = enableThinking
                    payload["chat_template_kwargs"] = ["enable_thinking": enableThinking]
                }
            }
            return payload

        case .anthropicCompatible:
            let budgetTokens = max(1024, min(4096, request.maxTokens))
            let effectiveMaxTokens: Int
            if enableThinking && includeThinkingControl {
                let baseExpanded = request.maxTokens >= 500 ? max(request.maxTokens * 2, 4096) : request.maxTokens
                effectiveMaxTokens = max(baseExpanded, budgetTokens + 512)
            } else {
                effectiveMaxTokens = request.maxTokens
            }

            let isOfficialAnthropic = (host == "api.anthropic.com")
            let effectiveTemp: Float = (isOfficialAnthropic && enableThinking && includeThinkingControl)
                ? 1.0
                : request.temperature

            var payload: [String: Any] = [
                "model": modelName,
                "max_tokens": effectiveMaxTokens,
                "temperature": effectiveTemp,
                "messages": [
                    ["role": "user", "content": request.userPrompt]
                ],
                "stream": stream
            ]
            if !trimmedSystem.isEmpty {
                payload["system"] = request.systemPrompt
            }

            if includeThinkingControl {
                if enableThinking {
                    payload["thinking"] = [
                        "type": "enabled",
                        "budget_tokens": budgetTokens
                    ]
                } else {
                    payload["thinking"] = [
                        "type": "disabled"
                    ]
                }
                if !isOfficialAnthropic {
                    // 本地 127.0.0.1:1234 / vLLM / SGLang 的 /v1/messages 端点通过 chat_template_kwargs 控制 Qwen3 等模型思考开关
                    payload["chat_template_kwargs"] = ["enable_thinking": enableThinking]
                }
            }
            return payload
        }
    }

    private func performSingleRequest(_ request: URLRequest) async throws -> String {
        let (data, response) = try await URLSession.shared.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw CompatibleAPIEngineError.httpError(-1, "无 HTTP 响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data.prefix(400), encoding: .utf8) ?? ""
            throw CompatibleAPIEngineError.httpError(http.statusCode, body)
        }

        let text = try Self.parseNonStreamingBody(data: data, style: style)
        guard !text.isEmpty else {
            throw CompatibleAPIEngineError.emptyResponse
        }
        return text
    }

    private func performStreamingRequest(
        _ request: URLRequest,
        onToken: (@Sendable (String) -> Void)?
    ) async throws -> String {
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CompatibleAPIEngineError.httpError(-1, "无 HTTP 响应")
        }

        if !(200..<300).contains(http.statusCode) {
            var errorData = Data()
            for try await b in bytes {
                errorData.append(b)
                if errorData.count >= 512 { break }
            }
            let detail = String(data: errorData, encoding: .utf8) ?? ""
            throw CompatibleAPIEngineError.httpError(http.statusCode, detail)
        }

        let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        // 若网关忽略 stream:true 直接返回普通 JSON，平滑降级解析整包
        if contentType.contains("application/json") && !contentType.contains("event-stream") {
            var fullData = Data()
            for try await b in bytes {
                try Task.checkCancellation()
                fullData.append(b)
            }
            let text = try Self.parseNonStreamingBody(data: fullData, style: style)
            if !text.isEmpty {
                onToken?(text)
                return text
            }
            throw CompatibleAPIEngineError.emptyResponse
        }

        var accumulated = ""
        var thinkingAccumulated = ""
        var didOpenThinkPreview = false
        var didCloseThinkPreview = false
        var rawLinesFallback: [String] = []

        for try await line in bytes.lines {
            try Task.checkCancellation()
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            if trimmed.hasPrefix("data:") {
                let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" {
                    break
                }
                let piece = Self.parseSSEStreamPiece(payload, style: style)
                if let thinkDelta = piece.thinkingDelta, !thinkDelta.isEmpty, accumulated.isEmpty {
                    if !didOpenThinkPreview {
                        didOpenThinkPreview = true
                        onToken?("<think>\n")
                    }
                    thinkingAccumulated += thinkDelta
                    onToken?(thinkDelta)
                }
                if let delta = piece.textDelta, !delta.isEmpty {
                    if didOpenThinkPreview && !didCloseThinkPreview {
                        didCloseThinkPreview = true
                        onToken?("\n</think>\n\n")
                    }
                    accumulated += delta
                    onToken?(delta)
                }
            } else if trimmed.hasPrefix("{") {
                rawLinesFallback.append(trimmed)
            }
        }

        if didOpenThinkPreview && !didCloseThinkPreview {
            onToken?("\n</think>\n")
        }

        if accumulated.isEmpty, !rawLinesFallback.isEmpty {
            let joined = rawLinesFallback.joined(separator: "\n")
            if let data = joined.data(using: .utf8),
               let parsed = try? Self.parseNonStreamingBody(data: data, style: style),
               !parsed.isEmpty {
                onToken?(parsed)
                return parsed
            }
        }

        return accumulated.isEmpty ? thinkingAccumulated : accumulated
    }

    // MARK: - Static JSON / SSE Parsers (便于纯离线单元测试覆盖)

    public static func parseNonStreamingBody(data: Data, style: APIProtocolStyle) throws -> String {
        switch style {
        case .openAICompatible:
            struct Message: Decodable {
                let content: String?
                let reasoning_content: String?
            }
            struct Choice: Decodable {
                let message: Message?
                let text: String?
            }
            struct Response: Decodable {
                let choices: [Choice]?
            }
            let decoded = try JSONDecoder().decode(Response.self, from: data)
            let primary = decoded.choices?.first?.message?.content ?? decoded.choices?.first?.text ?? ""
            if !primary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return primary
            }
            return decoded.choices?.first?.message?.reasoning_content ?? primary

        case .anthropicCompatible:
            struct ContentBlock: Decodable {
                let type: String?
                let text: String?
                let thinking: String?
            }
            struct Response: Decodable {
                let content: [ContentBlock]?
            }
            let decoded = try JSONDecoder().decode(Response.self, from: data)
            let texts = (decoded.content ?? []).compactMap { block -> String? in
                if block.type == nil || block.type == "text" {
                    return block.text
                }
                return nil
            }
            let joined = texts.joined()
            if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return joined
            }
            return (decoded.content ?? []).compactMap(\.thinking).joined()
        }
    }

    public static func parseSSEDataLine(_ jsonLine: String, style: APIProtocolStyle) -> String? {
        parseSSEStreamPiece(jsonLine, style: style).textDelta
    }

    public static func parseSSEStreamPiece(
        _ jsonLine: String,
        style: APIProtocolStyle
    ) -> (textDelta: String?, thinkingDelta: String?) {
        guard let data = jsonLine.data(using: .utf8) else { return (nil, nil) }
        switch style {
        case .openAICompatible:
            struct Delta: Decodable {
                let content: String?
                let reasoning_content: String?
            }
            struct Choice: Decodable {
                let delta: Delta?
            }
            struct Chunk: Decodable {
                let choices: [Choice]?
            }
            guard let chunk = try? JSONDecoder().decode(Chunk.self, from: data) else { return (nil, nil) }
            let delta = chunk.choices?.first?.delta
            return (delta?.content, delta?.reasoning_content)

        case .anthropicCompatible:
            struct Delta: Decodable {
                let type: String?
                let text: String?
                let thinking: String?
            }
            struct ContentBlock: Decodable {
                let type: String?
                let text: String?
                let thinking: String?
            }
            struct Event: Decodable {
                let type: String?
                let delta: Delta?
                let content_block: ContentBlock?
            }
            guard let event = try? JSONDecoder().decode(Event.self, from: data) else { return (nil, nil) }
            if event.type == "content_block_delta" {
                if event.delta?.type == "thinking_delta" {
                    return (nil, event.delta?.thinking)
                }
                if event.delta?.type == nil || event.delta?.type == "text_delta" {
                    return (event.delta?.text, nil)
                }
            } else if event.type == "content_block_start" {
                if event.content_block?.type == "thinking" {
                    return (nil, event.content_block?.thinking)
                }
                if event.content_block?.type == "text" {
                    return (event.content_block?.text, nil)
                }
            }
            return (nil, nil)
        }
    }
}
