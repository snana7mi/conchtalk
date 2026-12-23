/// 文件说明：GeminiStreamParser，Gemini 流式响应的解析。
import Foundation

/// GeminiStreamParser：
/// 每条事件都是一个完整的响应对象，带有新增的部分。没有专门的结束事件：给出 `finishReason` 之后连接关闭。
/// 工具调用一次给全。它和文字可能带有签名，全部附在第一个调用上，下一步原样带回。
nonisolated struct GeminiStreamParser: StreamResponseParser {
    let source: ProviderReplay.Source

    private var calls: [ToolCall] = []
    /// 要原样带回的输出。
    private var parts: [[String: Any]] = []
    private var hasText = false
    private var usage = StreamingTokenUsage()
    private var finishReason: String?
    private var finishMessage: String?
    /// 问题本身被拦下，模型没有回答。
    private var blockReason: String?
    private(set) var isFinished = false

    /// 模型的输出有问题，重新生成一次通常就好了。
    private static let brokenReplies: Set<String> = [
        "MALFORMED_FUNCTION_CALL", "UNEXPECTED_TOOL_CALL", "TOO_MANY_TOOL_CALLS", "MALFORMED_RESPONSE", "MISSING_THOUGHT_SIGNATURE",
    ]

    init(source: ProviderReplay.Source) {
        self.source = source
    }

    private var isBroken: Bool {
        calls.isEmpty && finishReason.map(Self.brokenReplies.contains) == true
    }

    var isComplete: Bool {
        blockReason != nil || finishReason != nil && !isBroken
    }

    mutating func handle(event: String?, json: [String: Any]) -> [StreamingDelta] {
        guard !isFinished else { return [] }
        if json["error"] is [String: Any] {
            isFinished = true
            return [.error(AIServiceError(streamEvent: json))]
        }
        readUsage(json["usageMetadata"] as? [String: Any] ?? [:])
        blockReason = (json["promptFeedback"] as? [String: Any])?["blockReason"] as? String ?? blockReason
        let candidate = (json["candidates"] as? [[String: Any]])?.first
        finishReason = candidate?["finishReason"] as? String ?? finishReason
        finishMessage = candidate?["finishMessage"] as? String ?? finishMessage
        return GeminiFormatStrategy.parts(of: json).compactMap { receive($0) }
    }

    private mutating func receive(_ part: [String: Any]) -> StreamingDelta? {
        var part = part.filter { !($0.value is NSNull) }
        if var call = part["functionCall"] as? [String: Any], let name = call["name"] as? String {
            // 较早的模型不给 ID。重复的 ID 也当作没有，否则两个结果无法区分
            let given = (call["id"] as? String).flatMap { id in id.isEmpty || calls.contains { $0.id == id } ? nil : id }
            call["id"] = given
            part["functionCall"] = call
            parts.append(part)
            let arguments = try? JSONSerialization.data(withJSONObject: call["args"] as? [String: Any] ?? [:], options: [.sortedKeys, .withoutEscapingSlashes])
            calls.append(ToolCall(
                id: given ?? "call_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24),
                name: name,
                arguments: arguments.map { String(decoding: $0, as: UTF8.self) } ?? ""
            ))
            return nil
        }

        let text = part["text"] as? String ?? ""
        let isThought = part["thought"] as? Bool == true
        let isSigned = part["thoughtSignature"] != nil
        if isSigned {
            // 签名只对它所在的这一段有效，不能和别的合并；这一段的文字可能是空的
            parts.append(part)
        } else if !isThought, !text.isEmpty {
            if let last = parts.last, last.count == 1, let previous = last["text"] as? String {
                parts[parts.count - 1] = ["text": previous + text]
            } else {
                parts.append(["text": text])
            }
        }
        guard !text.isEmpty else { return nil }
        if isThought { return .reasoning(text) }
        hasText = true
        return .content(text)
    }

    mutating func finish() -> [StreamingDelta] {
        guard !isFinished else { return [] }
        isFinished = true
        if isBroken {
            let message = [finishReason, finishMessage].compactMap(\.self).joined(separator: ": ")
            return [.error(AIServiceError.apiError(statusCode: 422, message: message))]
        }

        var deltas: [StreamingDelta] = usage.isEmpty ? [] : [.usage(usage)]
        // 没有传完的内容不能原样带回，只能由文字和调用重新组成
        if isComplete, !calls.isEmpty { calls[0].replay = ProviderReplay(source: source, items: parts) }
        deltas += calls.map(StreamingDelta.toolCall)
        guard calls.isEmpty else { return deltas + [.done] }

        if finishReason == "MAX_TOKENS" || finishReason == "CONTINUATION" {
            deltas.append(.content(OpenAIFormatStrategy.truncationNotice(hadText: hasText)))
        } else if !hasText, let reason = blockReason ?? finishReason, reason != "STOP" {
            // 大多是内容安全方面的原因，如 SAFETY、RECITATION
            deltas.append(.content("[Gemini did not answer. Reason: \(reason)]"))
        }
        return deltas + [.done]
    }

    /// 用量是累计值，后面的覆盖前面的。
    private mutating func readUsage(_ raw: [String: Any]) {
        func total(_ keys: String...) -> Int? {
            let values = keys.compactMap { raw[$0] as? Int }
            return values.isEmpty ? nil : values.reduce(0, +)
        }
        usage.inputTokens = total("promptTokenCount", "toolUsePromptTokenCount") ?? usage.inputTokens
        usage.outputTokens = total("candidatesTokenCount", "thoughtsTokenCount") ?? usage.outputTokens
        usage.cacheReadInputTokens = total("cachedContentTokenCount") ?? usage.cacheReadInputTokens
    }
}
