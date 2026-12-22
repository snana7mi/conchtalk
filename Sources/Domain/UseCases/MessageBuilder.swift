/// 文件说明：MessageBuilder，将应用内消息模型转换为 OpenAI 协议格式。
import Foundation

/// MessageBuilderOptions：控制消息构建行为的选项。
nonisolated struct MessageBuilderOptions: Sendable {
    /// assistant + tool_calls 历史消息是否附带 reasoning_content。
    var includeReasoningOnToolCallMessages: Bool = false
    /// 纯 assistant content 历史消息是否附带 reasoning_content。
    var includeReasoningOnPlainAssistantMessages: Bool = false
    /// 是否在当前这一轮的 assistant + tool_calls 消息上附带原样保存的 Anthropic thinking 块（私有键，见
    /// `MessageBuilder.anthropicThinkingBlocksKey`）。自愈「移除思考」重试时关闭。
    var includeAnthropicThinkingBlocks: Bool = true
    /// 最后一条用户消息之后的内容是否属于正在进行的这一轮。
    /// 新问题还没放进历史时为 false：历史里全是已经结束的轮次。
    var lastTurnIsOpen: Bool = true
    /// 只有来自这个协议和端点的原始输出才会附上（私有键 `MessageBuilder.providerItemsKey`）。
    var replaySource: ProviderReplay.Source? = nil
    /// 已经结束的轮次也原样发回服务商给的调用 ID。
    /// 有的服务商只认自己的写法：Mistral 必须正好 9 位字母数字，第三方托管的 Kimi K2 必须是 `functions.名字:序号`。
    var keepsProviderCallIDs = false

    /// 已经结束的轮次里，这个 ID 能不能原样发回。OpenAI 最多收 40 个字符。
    fileprivate func keeps(_ callID: String) -> Bool {
        keepsProviderCallIDs && (1...40).contains(callID.count)
    }
}

/// MessageBuilder：
/// 将应用内 [Message] 转为 OpenAI Chat Completions 协议的消息数组。
/// 纯函数，不持有状态。不含 system prompt — 由调用方在数组头部插入。
/// 其他协议的 `APIFormatStrategy` 从这个格式再转换，需要的额外信息放在 `_` 开头的私有键里。
nonisolated enum MessageBuilder {

    /// 私有键：assistant 消息上原样保存的 Anthropic thinking 块数组（`[[String: Any]]`）。
    static let anthropicThinkingBlocksKey = "_anthropic_thinking_blocks"
    /// 私有键：thinking 块前面的内容改写过。
    static let staleThinkingKey = "_anthropic_thinking_stale"
    /// 私有键：模型这次回复的原始输出项（`[[String: Any]]`）。
    static let providerItemsKey = "_provider_items"
    /// 私有键：这条工具结果是失败的。
    static let failedResultKey = "_failed"

    /// 转换消息历史为 OpenAI 协议格式。
    static func build(from history: [Message], options: MessageBuilderOptions = MessageBuilderOptions()) -> [[String: Any]] {
        let messages = history.filter(isVisibleToModel)
        // 思考块和签名只在当前这一轮里有用，服务商给的调用 ID 见 `keepsProviderCallIDs`
        let openTurnStart = options.lastTurnIsOpen
            ? (messages.lastIndex { $0.role == .user }.map { $0 + 1 } ?? 0)
            : messages.count

        var result: [[String: Any]] = []
        var index = 0
        while index < messages.count {
            let message = messages[index]
            if message.role == .assistant || message.toolCall != nil {
                let reply = ModelReply(in: messages, at: index)
                result += reply.converted(isOpenTurn: index >= openTurnStart, options: options)
                result += reply.inBetween.compactMap(plainMessage)
                index = reply.end
            } else {
                if let plain = plainMessage(message) { result.append(plain) }
                index += 1
            }
        }
        return result
    }

    /// `index` 是否是一次模型回复中间的位置。压缩历史时不能从这里切开。
    static func splitsReply(at index: Int, in messages: [Message]) -> Bool {
        guard index > 0, index < messages.count, let call = messages[index].toolCall else { return false }
        let previous = messages[index - 1]
        if previous.role == .assistant { return true }
        guard let responseID = call.responseID else { return false }
        return messages[..<index].last { $0.toolCall != nil }?.toolCall?.responseID == responseID
    }

    /// 只给用户看的消息不发给模型。
    private static func isVisibleToModel(_ message: Message) -> Bool {
        guard !message.isLoading, !message.isDirectAgentStep else { return false }
        guard message.role == .system, message.toolCall == nil else { return true }
        // 激活技能的工具结果里已经写明，不用再说一遍
        return ![.error, .contextBreak, .skillLoaded].contains(message.systemMessageType)
    }

    /// 与工具调用无关的消息。
    private static func plainMessage(_ message: Message) -> [String: Any]? {
        switch message.role {
        case .user, .assistant:
            return ["role": message.role.rawValue, "content": message.content]
        case .command:
            // 没有关联调用的卡片（如 subagent 结论）不能按 tool result 发送，作为普通上下文保留
            let summary = message.toolOutput ?? message.content
            return summary.isEmpty ? nil : ["role": "user", "content": "[Command result: \(message.content)]\n\(summary)"]
        case .system:
            // 系统消息发送给 AI 时使用英文，避免本地化文本影响 AI 的语言选择
            return ["role": "user", "content": "[System: \(englishSystemContent(for: message))]"]
        }
    }

    /// 将系统消息转为英文描述，确保 AI 始终看到英文上下文。
    private static func englishSystemContent(for msg: Message) -> String {
        switch msg.systemMessageType {
        case .connected:
            return "SSH connection established"
        case .disconnected:
            return "SSH disconnected"
        case .connectionLost:
            return "Connection lost unexpectedly"
        case .reconnected:
            return "SSH connection restored"
        case .connectionFailed:
            return "Connection failed"
        case .info:
            return "Connected to server"
        case .commandDenied:
            return "Command denied by user"
        case .skillLoaded, .contextBreak, .error, .aiContext, .none:
            return msg.content
        }
    }
}

/// ModelReply：
/// 历史里属于同一次模型回复的消息：先说的话，加上它发起的全部工具调用。
/// 应用内每个调用是一条消息，协议要求它们合在一条 assistant 消息里，全部结果紧跟其后。
private nonisolated struct ModelReply {
    let text: Message?
    let calls: [(message: Message, call: ToolCall)]
    /// 夹在这些调用中间的其他消息，要放到全部结果之后。
    let inBetween: [Message]
    /// 下一条未处理消息的位置。
    let end: Int

    init(in messages: [Message], at start: Int) {
        text = messages[start].role == .assistant ? messages[start] : nil
        var calls: [(Message, ToolCall)] = []
        var inBetween: [Message] = []
        var end = text == nil ? start : start + 1
        var others: [Message] = []

        for index in end..<messages.count {
            let message = messages[index]
            if let call = message.toolCall {
                if let first = calls.first?.1, first.responseID == nil || first.responseID != call.responseID { break }
                calls.append((message, call))
                inBetween += others
                others = []
                end = index + 1
            } else if calls.isEmpty || message.role == .user || message.role == .assistant {
                break
            } else {
                others.append(message)
            }
        }
        self.calls = calls
        self.inBetween = inBetween
        self.end = end
    }

    func converted(isOpenTurn: Bool, options: MessageBuilderOptions) -> [[String: Any]] {
        var assistant: [String: Any] = ["role": "assistant", "content": text?.content ?? NSNull()]
        guard let first = calls.first else {
            if options.includeReasoningOnPlainAssistantMessages {
                assistant["reasoning_content"] = text?.reasoningContent ?? ""
            }
            return [assistant]
        }

        // 已经结束的轮次默认换成自己生成的 ID：各家对格式和重复的要求不同，换了服务商也能用
        let ids = calls.map { message, call in
            isOpenTurn || options.keeps(call.id)
                ? call.id : "call_" + message.id.uuidString.replacingOccurrences(of: "-", with: "").prefix(24)
        }
        assistant["tool_calls"] = zip(calls, ids).map { entry, id in
            [
                "id": id,
                "type": "function",
                "function": [
                    "name": entry.call.toolName,
                    // 没传完的参数不是合法 JSON，有的服务商会因此拒绝整个请求
                    "arguments": entry.call.argumentsJSON.isEmpty || !entry.call.hasValidArgumentsJSON
                        ? "{}" : String(decoding: entry.call.argumentsJSON, as: UTF8.self),
                ] as [String: Any],
            ] as [String: Any]
        }
        if options.includeReasoningOnToolCallMessages {
            assistant["reasoning_content"] = text?.reasoningContent ?? first.message.reasoningContent ?? ""
        }
        if isOpenTurn {
            if options.includeAnthropicThinkingBlocks,
               let blocks = calls.lazy.compactMap({ $0.call.thinkingBlocks }).first, !blocks.isEmpty {
                assistant[MessageBuilder.anthropicThinkingBlocksKey] = blocks.map(\.anthropicContentBlock)
                if first.message.hasStaleThinking { assistant[MessageBuilder.staleThinkingKey] = true }
            }
            if let replay = calls.lazy.compactMap({ $0.call.replay }).first, replay.source == options.replaySource {
                assistant[MessageBuilder.providerItemsKey] = replay.items
            }
        }

        return [assistant] + zip(calls, ids).map { entry, id in
            var result: [String: Any] = [
                "role": "tool",
                "tool_call_id": id,
                "content": ToolResultText.text(for: entry.message),
            ]
            if entry.call.outcome?.isFailure == true { result[MessageBuilder.failedResultKey] = true }
            return result
        }
    }
}
