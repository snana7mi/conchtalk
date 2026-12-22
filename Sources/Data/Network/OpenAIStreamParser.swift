/// 文件说明：OpenAIStreamParser，Chat Completions 流式事件的解析。
import Foundation

/// OpenAIStreamParser：
/// 正文和推理立即交出；工具调用的参数是一小段一小段来的，收完才交出。
nonisolated struct OpenAIStreamParser: StreamResponseParser {
    let source: ProviderReplay.Source

    private var calls: [(id: String?, name: String?, args: String)] = []
    /// 服务商给的 index 对应 `calls` 里的哪一个。
    private var positions: [Int: Int] = [:]
    /// 附在调用上的内容，按 `calls` 里的位置存。Gemini 的签名在这里，下一步不带回去会被拒绝。
    private var extraContent: [Int: [String: Any]] = [:]
    private var finishReason: String?
    private var producedText = false
    private(set) var isFinished = false

    init(source: ProviderReplay.Source) {
        self.source = source
    }

    var isComplete: Bool {
        if isFinished || finishReason != nil { return true }
        // 有的兼容端点不发 finish_reason。内容看起来是完整的就接受。
        if calls.isEmpty { return producedText }
        return toolCalls.allSatisfy(\.hasValidArgumentsJSON)
    }

    mutating func handle(event: String?, json: [String: Any]) -> [StreamingDelta] {
        guard !isFinished else { return [] }
        if let error = json["error"], !(error is NSNull) {
            isFinished = true
            return [.error(AIServiceError(streamEvent: json))]
        }

        var deltas: [StreamingDelta] = []
        // usage 通常在 choices 为空的最后一个 chunk 中
        if let usage = OpenAIFormatStrategy.parseUsage(from: json) { deltas.append(.usage(usage)) }
        guard let choice = (json["choices"] as? [[String: Any]])?.first else { return deltas }
        if let reason = choice["finish_reason"] as? String { finishReason = reason }
        // 不支持流式的端点会一次返回完整的 message
        guard let delta = (choice["delta"] ?? choice["message"]) as? [String: Any] else { return deltas }

        // DeepSeek 等用 reasoning_content，OpenRouter、vLLM 等用 reasoning
        if let reasoning = delta["reasoning_content"] as? String ?? delta["reasoning"] as? String, !reasoning.isEmpty {
            deltas.append(.reasoning(reasoning))
        }
        if let content = delta["content"] as? String ?? delta["refusal"] as? String, !content.isEmpty {
            producedText = true
            deltas.append(.content(content))
        }
        for call in delta["tool_calls"] as? [[String: Any]] ?? [] { accumulate(call) }
        return deltas
    }

    mutating func finish() -> [StreamingDelta] {
        guard !isFinished else { return [] }
        isFinished = true
        var toolCalls = toolCalls
        if !toolCalls.isEmpty, !extraContent.isEmpty {
            let items = extraContent.sorted { $0.key < $1.key }.map { position, content -> [String: Any] in
                ["id": calls[position].id ?? "", OpenAIFormatStrategy.extraContentKey: content]
            }
            toolCalls[0].replay = ProviderReplay(source: source, items: items)
        }
        var deltas = toolCalls.map(StreamingDelta.toolCall)
        if deltas.isEmpty, finishReason == "length" {
            deltas.append(.content(OpenAIFormatStrategy.truncationNotice(hadText: producedText)))
        } else if deltas.isEmpty, !producedText, finishReason == "content_filter" {
            deltas.append(.content(Self.refusalNotice))
        }
        return deltas + [.done]
    }

    private var toolCalls: [ToolCall] {
        OpenAIFormatStrategy.finalizeToolCalls(calls, finishReason: finishReason ?? "length")
    }

    private mutating func accumulate(_ chunk: [String: Any]) {
        let index = chunk["index"] as? Int ?? 0
        let id = (chunk["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let position: Int
        // 有的端点把几个调用都标成 index 0，只能靠 id 区分
        if let known = positions[index], id == nil || calls[known].id == nil || calls[known].id == id {
            position = known
        } else {
            position = calls.count
            positions[index] = position
            calls.append((id: nil, name: nil, args: ""))
        }

        if let id { calls[position].id = id }
        if let content = chunk[OpenAIFormatStrategy.extraContentKey] as? [String: Any] { extraContent[position] = content }
        guard let function = chunk["function"] as? [String: Any] else { return }
        if let name = function["name"] as? String, !name.isEmpty {
            // 清理开源模型可能泄漏的特殊 token 后缀（如 <|channel|>、<|end|> 等）
            calls[position].name = name.replacing(/<\|[^|]+\|>/, with: "")
            if calls[position].id == nil { calls[position].id = "call_" + UUID().uuidString }
        }
        if let args = function["arguments"] as? String { calls[position].args += args }
    }
}
