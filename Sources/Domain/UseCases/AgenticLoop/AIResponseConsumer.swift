/// 文件说明：AIResponseConsumer，消费 AI 流式响应并解析结果。
import Foundation

/// AIResponseConsumer：
/// 消费 AI 流式响应流，累积 reasoning 和 content 文本，收集工具调用，支持 UI 回调节流（150ms）。
nonisolated enum AIResponseConsumer {
    /// 界面回调的最小间隔，视觉流畅且降低 SwiftUI 布局压力。
    private static let updateInterval: Duration = .milliseconds(150)

    /// 调试输出 token 用量（含提示缓存读写），Release 构建为空操作。
    static func logUsage(_ usage: StreamingTokenUsage) {
        #if DEBUG
        func text(_ value: Int?) -> String { value.map { String($0) } ?? "-" }
        print("[AIResponseConsumer] usage input=\(text(usage.inputTokens)) output=\(text(usage.outputTokens)) cacheRead=\(text(usage.cacheReadInputTokens)) cacheWrite=\(text(usage.cacheCreationInputTokens))")
        #endif
    }

    /// 消费流式响应直到结束。
    /// - Parameters:
    ///   - stream: AI 流式响应事件流。
    ///   - onReasoning: 推理文本回调（传递当前累积全文，重试时传空串）。
    ///   - onContent: 正文文本回调（传递当前累积全文，重试时传空串）。
    ///   - onRetrying: 与 AI 服务的连接出了问题、正在重试时传 true，收到新内容后传 false。
    /// - Returns: 模型的完整回复。既没有正文也没有工具调用时，正文是给用户看的说明。
    /// - Throws: 当流中收到 `.error` 事件时抛出对应错误。
    static func consume(
        stream: AsyncStream<StreamingDelta>,
        onReasoning: @MainActor @Sendable (String) -> Void,
        onContent: @MainActor @Sendable (String) -> Void,
        onRetrying: @MainActor @Sendable (Bool) -> Void = { _ in }
    ) async throws -> AIReply {
        try Task.checkCancellation()

        var reasoning = ""
        var content = ""
        var toolCalls: [ToolCall] = []
        var isRetrying = false
        var lastReasoningUpdate: ContinuousClock.Instant = .now - .seconds(1)
        var lastContentUpdate: ContinuousClock.Instant = .now - .seconds(1)

        for await delta in stream {
            try Task.checkCancellation()
            if isRetrying, delta.isOutput {
                isRetrying = false
                await onRetrying(false)
            }
            switch delta {
            case .reasoning(let chunk):
                reasoning += chunk
                if .now - lastReasoningUpdate >= updateInterval {
                    await onReasoning(reasoning)
                    lastReasoningUpdate = .now
                }
            case .content(let chunk):
                content += chunk
                if .now - lastContentUpdate >= updateInterval {
                    await onContent(content)
                    lastContentUpdate = .now
                }
            case .toolCall(let toolCall):
                toolCalls.append(toolCall)
            case .retrying:
                // 重新请求会从头生成，断掉之前收到的部分作废
                if !reasoning.isEmpty { await onReasoning("") }
                if !content.isEmpty { await onContent("") }
                (reasoning, content, toolCalls) = ("", "", [])
                isRetrying = true
                await onRetrying(true)
            case .usage(let usage):
                // 仅用于调试观察提示缓存命中情况，不影响流程
                logUsage(usage)
            case .done:
                break
            case .error(let error):
                if isRetrying { await onRetrying(false) }
                throw error
            }
        }
        try Task.checkCancellation()
        if isRetrying { await onRetrying(false) }

        // 流结束后推送最终完整文本，确保末尾 token 不因节流被丢弃
        if !reasoning.isEmpty { await onReasoning(reasoning) }
        if !content.isEmpty { await onContent(content) }

        var reply = AIReply(reasoning: reasoning.isEmpty ? nil : reasoning, toolCalls: toolCalls)
        if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            reply.text = content
        } else if toolCalls.isEmpty {
            reply.text = emptyReplyText(hadReasoning: !reasoning.isEmpty)
        }
        let responseID = UUID().uuidString
        for index in reply.toolCalls.indices where reply.toolCalls[index].responseID == nil {
            reply.toolCalls[index].responseID = responseID
        }
        return reply
    }

    /// 避免向 UI 持久化空 assistant 气泡。只有推理没有正文时，通常是输出额度被推理用完了。
    static func emptyReplyText(hadReasoning: Bool) -> String {
        hadReasoning
            ? String(localized: "[The model used all available tokens for reasoning and produced no visible reply. Try sending the message again or switching to a different model.]", bundle: LanguageSettings.currentBundle)
            : String(localized: "[The model returned no visible reply. Try sending the message again.]", bundle: LanguageSettings.currentBundle)
    }
}
