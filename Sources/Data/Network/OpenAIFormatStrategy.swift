/// 文件说明：OpenAIFormatStrategy，OpenAI Chat Completions 接口的线上格式实现。
import Foundation

/// OpenAIFormatStrategy：
/// 适用于 OpenAI、DeepSeek 及所有兼容 Chat Completions 的端点。
/// 应用内的消息本来就是这种格式，只需要去掉私有键。
nonisolated struct OpenAIFormatStrategy: APIFormatStrategy {

    /// 主循环流式请求的 `reasoning_effort`（用户在设置中选择思考力度时才发送）；nil 不发送。
    let reasoningEffort: String?
    /// 端点拒绝过、不再发送的参数。
    private(set) var rejectedParameters: Set<String> = []
    /// 端点要求工具调用带签名，而历史里的签名丢了，要补上占位值。
    private(set) var fillsMissingSignatures = false

    /// 服务商附在工具调用上的内容。Gemini 的兼容接口把签名放在这里。
    static let extraContentKey = "extra_content"

    init(reasoningEffort: String? = nil) {
        self.reasoningEffort = reasoningEffort
    }

    // MARK: - 请求

    func requestURL(endpoint: String, model: String, streaming: Bool) -> URL? {
        Self.requestURL(endpoint: endpoint, path: "/chat/completions", accepted: ["/completions"])
    }

    func setAuthHeaders(on request: inout URLRequest, apiKey: String) {
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("ConchTalk", forHTTPHeaderField: "X-Title")
    }

    func buildStreamingRequestBody(
        messages: [[String: Any]],
        model: String,
        toolDefinitions: [[String: Any]]
    ) throws -> Data {
        var body: [String: Any] = [
            "messages": outgoing(messages),
            "stream": true,
        ]
        if !model.isEmpty { body["model"] = model }
        if !toolDefinitions.isEmpty { body["tools"] = toolDefinitions }
        body["reasoning_effort"] = reasoningEffort
        return try serialized(body)
    }

    func buildNonStreamingRequestBody(
        messages: [[String: Any]],
        model: String,
        maxTokens: Int?,
        temperature: Double?,
        reasoningEffort: String?
    ) throws -> Data {
        var body: [String: Any] = [
            "messages": outgoing(messages),
            "stream": false,
        ]
        if !model.isEmpty { body["model"] = model }
        body["max_tokens"] = maxTokens
        body["temperature"] = temperature
        body["reasoning_effort"] = reasoningEffort
        return try serialized(body)
    }

    /// 剔除消息上的私有键（`_` 前缀，如 Anthropic thinking 块），避免严格的兼容端点报未知字段。
    /// 模型上一步附在工具调用上的内容放回原处。
    private func outgoing(_ messages: [[String: Any]]) -> [[String: Any]] {
        messages.map { message in
            var result = message.filter { !$0.key.hasPrefix("_") }
            if let calls = message["tool_calls"] as? [[String: Any]], !calls.isEmpty {
                result["tool_calls"] = restored(calls, from: message[MessageBuilder.providerItemsKey] as? [[String: Any]] ?? [])
            }
            return result
        }
    }

    private func restored(_ calls: [[String: Any]], from items: [[String: Any]]) -> [[String: Any]] {
        var calls = calls
        for index in calls.indices {
            let item = items.first { $0["id"] as? String == calls[index]["id"] as? String }
            calls[index][Self.extraContentKey] = item?[Self.extraContentKey]
        }
        // 每次回复只有第一个调用必须有签名
        if fillsMissingSignatures, calls[0][Self.extraContentKey] == nil {
            calls[0][Self.extraContentKey] = ["google": ["thought_signature": GeminiFormatStrategy.placeholderSignature]]
        }
        return calls
    }

    // MARK: - 被拒绝的参数

    func adjusted(after error: AIServiceError) -> (any APIFormatStrategy)? {
        guard case .apiError(_, let message) = error else { return nil }
        let text = message.lowercased()
        // OpenAI 较新的模型只能在 Responses 接口里调用工具，报错时会写明改用哪个接口
        if text.contains("v1/responses") || text.contains("responses api") {
            return OpenAIResponsesFormatStrategy(reasoningEffort: reasoningEffort)
        }
        if !fillsMissingSignatures, text.contains("thought_signature") || text.contains("thought signature") {
            var adjusted = self
            adjusted.fillsMissingSignatures = true
            return adjusted
        }
        guard let parameter = ["reasoning_effort", "max_tokens", "temperature"].first(where: {
            text.contains($0) && !rejectedParameters.contains($0)
        }) else { return nil }
        var adjusted = self
        adjusted.rejectedParameters.insert(parameter)
        return adjusted
    }

    private func serialized(_ body: [String: Any]) throws -> Data {
        var body = body
        for parameter in rejectedParameters {
            let value = body.removeValue(forKey: parameter)
            // OpenAI 的推理模型把它改了名字
            if parameter == "max_tokens" { body["max_completion_tokens"] = value }
        }
        return try Self.serialize(body)
    }

    // MARK: - 响应

    func makeStreamParser(source: ProviderReplay.Source) -> any StreamResponseParser {
        OpenAIStreamParser(source: source)
    }

    func parseNonStreamingContent(from data: Data) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choice = (json["choices"] as? [[String: Any]])?.first,
              let message = choice["message"] as? [String: Any] else { throw AIServiceError.invalidResponse }
        let finishReason = choice["finish_reason"] as? String
        switch Self.ending(finishReason) {
        case .complete: break
        // 没写完或者被拦下的回复不能当成结果
        case .truncated, .filtered: throw AIServiceError.invalidResponse
        case .interrupted: throw Self.interruption(finishReason)
        }
        let text = Self.withoutThinking(Self.parts(of: message).text).trimmingCharacters(in: .whitespacesAndNewlines)
        // 输出额度全被推理用完时没有正文
        guard !text.isEmpty else { throw AIServiceError.invalidResponse }
        return text
    }

    /// 一段回复里的推理和正文。流式的 `delta` 和一次返回的 `message` 写法相同。
    static func parts(of message: [String: Any]) -> (reasoning: String, text: String) {
        // DeepSeek 等用 reasoning_content，OpenRouter、vLLM 等用 reasoning
        var reasoning = message["reasoning_content"] as? String ?? message["reasoning"] as? String ?? ""
        if let text = message["content"] as? String { return (reasoning, text) }
        // Mistral 会思考的模型把内容分成几段，每段是思考或者正文
        var text = ""
        for case let part as [String: Any] in message["content"] as? [Any] ?? [] {
            text += part["text"] as? String ?? ""
            for case let thought as [String: Any] in part["thinking"] as? [Any] ?? [] { reasoning += thought["text"] as? String ?? "" }
        }
        return (reasoning, text)
    }

    /// 回复是怎么结束的。
    enum Ending {
        case complete, truncated, filtered, interrupted
    }

    /// 正常结束的写法各家不同，所以只认不正常的。
    static func ending(_ finishReason: String?) -> Ending {
        switch finishReason {
        case "length", "model_length", "model_context_window_exceeded": .truncated
        case "content_filter", "sensitive": .filtered
        // 写到一半，服务商资源不足或者出错了
        case "insufficient_system_resource", "network_error", "error": .interrupted
        default: .complete
        }
    }

    /// 服务商写到一半停下时的错误。和它返回 503 一样，过一会儿可以重试。
    static func interruption(_ finishReason: String?) -> AIServiceError {
        .apiError(statusCode: 503, message: "The provider stopped halfway through its reply (\(finishReason ?? "unknown")).")
    }

    /// 有的兼容服务把思考写在正文开头：`<think>…</think>`，有的还漏掉开头的标记。
    private static func withoutThinking(_ content: String) -> Substring {
        guard let end = content.range(of: "</think>") else { return content[...] }
        let thinking = content[..<end.lowerBound]
        // 正文里也可能提到这个标记。这时前面已经有别的内容，或者紧挨着空格、引号、括号
        let isMarker = if let opening = thinking.range(of: "<think>") {
            thinking[..<opening.lowerBound].allSatisfy(\.isWhitespace)
        } else {
            thinking.last.map { !" `'\"([{“‘「『（【".contains($0) } ?? true
        }
        return isMarker ? content[end.upperBound...] : content[...]
    }

    /// 流结束后把按 index 累积的原始工具调用转换为 `ToolCall`。
    /// - Parameter isTruncated: 回复没有写完。参数 JSON 不完整的调用标记为截断，交由执行层反馈给模型。
    static func finalizeToolCalls(_ raw: [(id: String?, name: String?, args: String)], isTruncated: Bool) -> [ToolCall] {
        raw.compactMap { tc in
            guard let id = tc.id, let name = tc.name else { return nil }
            var toolCall = ToolCall(id: id, name: name, arguments: tc.args)
            if isTruncated && !toolCall.hasValidArgumentsJSON {
                toolCall.truncatedByMaxTokens = true
            }
            return toolCall
        }
    }

    /// 回复文本被截断（finish_reason=length）时追加的提示（英文：会作为 assistant 文本回放给模型）。
    static func truncationNotice(hadText: Bool) -> String {
        (hadText ? "\n\n" : "") + "[Reply cut off: the model reached its output token limit. Send “continue” to let it finish.]"
    }

    /// 解析 chunk 中的 usage（OpenAI 仅在请求 stream_options.include_usage 时于最后一个 chunk 返回；
    /// 部分兼容服务商默认返回）。本端不主动请求，避免不支持 stream_options 的服务商报错。
    static func parseUsage(from chunk: [String: Any]) -> StreamingTokenUsage? {
        guard let raw = chunk["usage"] as? [String: Any] else { return nil }
        var usage = StreamingTokenUsage()
        usage.inputTokens = raw["prompt_tokens"] as? Int
        usage.outputTokens = raw["completion_tokens"] as? Int
        if let details = raw["prompt_tokens_details"] as? [String: Any] {
            usage.cacheReadInputTokens = details["cached_tokens"] as? Int
        }
        return usage.isEmpty ? nil : usage
    }
}
