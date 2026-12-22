/// 文件说明：OpenAIResponsesStreamParser，OpenAI Responses 流式事件的解析。
import Foundation

/// OpenAIResponsesStreamParser：
/// 正文和推理立即交出。每个输出项（推理、文字、工具调用）完成时会再完整地发一遍，
/// 结束时交出工具调用，并把全部输出项附在第一个调用上，下一步原样带回。
nonisolated struct OpenAIResponsesStreamParser: StreamResponseParser {
    let source: ProviderReplay.Source

    private var responseID: String?
    /// 输出项，键是它们的顺序。工具调用在传完之前就放进来，中途断开时才知道缺了什么。
    private var items: [Int: [String: Any]] = [:]
    private var text = SectionedText()
    private var reasoning = SectionedText()
    private var incompleteReason: String?
    private(set) var isComplete = false
    private(set) var isFinished = false

    init(source: ProviderReplay.Source) {
        self.source = source
    }

    mutating func handle(event: String?, json: [String: Any]) -> [StreamingDelta] {
        guard !isFinished else { return [] }
        let index = json["output_index"] as? Int ?? 0

        switch json["type"] as? String ?? event {
        case "response.output_text.delta", "response.refusal.delta":
            return text.append(json).map { [.content($0)] } ?? []

        case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
            return reasoning.append(json).map { [.reasoning($0)] } ?? []

        case "response.output_item.added", "response.output_item.done":
            items[index] = json["item"] as? [String: Any]
            return []

        case "response.function_call_arguments.delta":
            let arguments = items[index]?["arguments"] as? String ?? ""
            items[index]?["arguments"] = arguments + (json["delta"] as? String ?? "")
            return []

        case "response.completed", "response.incomplete":
            return receive(json["response"] as? [String: Any] ?? [:]) + finish()

        case "response.failed":
            isFinished = true
            return [.error(AIServiceError(streamEvent: json["response"] as? [String: Any] ?? json))]

        case "error":
            isFinished = true
            return [.error(AIServiceError(streamEvent: json))]

        case nil where json["object"] as? String == "response":
            // 端点忽略了 stream 参数，一次返回完整的回复
            return receive(json) + finish()

        case nil where json["error"] is [String: Any]:
            isFinished = true
            return [.error(AIServiceError(streamEvent: json))]

        default:
            return []
        }
    }

    /// 处理结束事件里的完整回复。
    private mutating func receive(_ response: [String: Any]) -> [StreamingDelta] {
        isComplete = true
        responseID = response["id"] as? String
        incompleteReason = (response["incomplete_details"] as? [String: Any])?["reason"] as? String

        // 以结束事件里的为准：有的服务商只在这里给出加密的推理内容。也有的在这里留空，那就用逐项收到的
        let output = response["output"] as? [[String: Any]] ?? []
        if output.count >= items.count { items = Dictionary(uniqueKeysWithValues: zip(0..., output)) }

        var deltas: [StreamingDelta] = []
        let reply = OpenAIResponsesFormatStrategy.outputText(of: orderedItems)
        if text.isEmpty, !reply.isEmpty {
            text.append(["delta": reply])
            deltas.append(.content(reply))
        }
        if let usage = Self.usage(from: response) { deltas.append(.usage(usage)) }
        return deltas
    }

    mutating func finish() -> [StreamingDelta] {
        guard !isFinished else { return [] }
        isFinished = true

        let hitOutputLimit = incompleteReason == "max_output_tokens"
        var calls = orderedItems.compactMap(ToolCall.init(responsesItem:))
        for index in calls.indices {
            calls[index].responseID = responseID
            if !calls[index].hasValidArgumentsJSON, hitOutputLimit || !isComplete { calls[index].truncatedByMaxTokens = true }
        }
        // 没有传完的内容不能原样带回，只能由文字和调用重新组成
        if isComplete, !calls.isEmpty, calls.allSatisfy(\.hasValidArgumentsJSON) {
            calls[0].replay = ProviderReplay(source: source, items: orderedItems.compactMap(Self.replayable))
        }

        var deltas = calls.map(StreamingDelta.toolCall)
        if deltas.isEmpty, hitOutputLimit {
            deltas.append(.content(OpenAIFormatStrategy.truncationNotice(hadText: !text.isEmpty)))
        } else if deltas.isEmpty, text.isEmpty, incompleteReason == "content_filter" {
            deltas.append(.content(Self.refusalNotice))
        }
        return deltas + [.done]
    }

    private var orderedItems: [[String: Any]] {
        items.sorted { $0.key < $1.key }.map(\.value)
    }

    /// 可以带回的输出项。没有内容的推理项要去掉：服务商只能按 id 去找，而对话没有保存在它那里。
    private static func replayable(_ item: [String: Any]) -> [String: Any]? {
        // 有的服务商会返回 null，却不接受 null
        let item = item.filter { !($0.value is NSNull) }
        guard item["type"] as? String == "reasoning" else { return item }
        // 推理原文放在哪里各家不同：DeepSeek 用 content，通义千问和 Kimi 用 summary
        let hasText = ["content", "summary"].contains { (item[$0] as? [Any])?.isEmpty == false }
        return hasText || item["encrypted_content"] != nil ? item : nil
    }

    private static func usage(from response: [String: Any]) -> StreamingTokenUsage? {
        guard let raw = response["usage"] as? [String: Any] else { return nil }
        let usage = StreamingTokenUsage(
            inputTokens: raw["input_tokens"] as? Int,
            outputTokens: raw["output_tokens"] as? Int,
            cacheReadInputTokens: (raw["input_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int
        )
        return usage.isEmpty ? nil : usage
    }
}

/// SectionedText：一次回复里的正文或推理可能分成几段，段与段之间空一行。
private nonisolated struct SectionedText {
    private var section: [Int]?

    var isEmpty: Bool { section == nil }

    /// 返回要交出的文字；事件里没有文字时返回 nil。
    @discardableResult
    mutating func append(_ json: [String: Any]) -> String? {
        guard let delta = json["delta"] as? String, !delta.isEmpty else { return nil }
        let current = ["output_index", "content_index", "summary_index"].map { json[$0] as? Int ?? 0 }
        defer { section = current }
        return isEmpty || section == current ? delta : "\n\n" + delta
    }
}

private nonisolated extension ToolCall {
    init?(responsesItem item: [String: Any]) {
        guard item["type"] as? String == "function_call",
              let id = item["call_id"] as? String, let name = item["name"] as? String else { return nil }
        self.init(id: id, name: name, arguments: item["arguments"] as? String ?? "")
    }
}
