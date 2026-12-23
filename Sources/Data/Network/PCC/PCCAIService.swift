/// 文件说明：PCCAIService，基于 Apple Foundation Models（Private Cloud Compute 服务器模型）的 AI 服务实现。
import Foundation
import FoundationModels

/// PCCAIService：
/// 使用 `PrivateCloudComputeLanguageModel` + `LanguageModelSession` 实现 `AIServiceProtocol`。
/// - 历史消息沿用 `MessageBuilder` 的 OpenAI 格式，再映射为 `Transcript`，与自有端点语义一致。
/// - 工具只声明不执行：模型调用工具时会话被中断，调用以 `.toolCall` 交回上层，
///   由现有审批（SSH 确认）与执行流程处理，结果写入历史后经 `sendToolResultStreaming` 继续。
/// - PCC 不可用 / 额度用尽 / 网络或服务失败时产出 `PCCServiceError`，由 `RoutingAIService` 决定重试还是改用自有端点。
@available(iOS 27.0, macOS 27.0, *)
nonisolated final class PCCAIService: AIServiceProtocol, ToolScopableAIService, @unchecked Sendable {
    /// 工具结果回填后用于驱动下一轮回复的提示（Foundation Models 每轮需要一个新的 prompt）。
    /// 它看起来像用户说的话。回复要用用户最近一条消息的语言，所以写明这一句不算。
    static let toolContinuationPrompt = "[System: The tool results are above. Continue the task. This line is not from the user; keep writing in the language of the user's own latest message.]"

    private let toolRegistry: ToolRegistryProtocol
    private let skillRegistry: any SkillLookingUp
    private let trustedInstructions: String?
    private let model: PrivateCloudComputeLanguageModel
    private let defaults: UserDefaults

    init(
        toolRegistry: ToolRegistryProtocol,
        skillRegistry: any SkillLookingUp,
        trustedInstructions: String? = nil,
        model: PrivateCloudComputeLanguageModel = PrivateCloudComputeLanguageModel(),
        defaults: UserDefaults = .standard
    ) {
        self.toolRegistry = toolRegistry
        self.skillRegistry = skillRegistry
        self.trustedInstructions = trustedInstructions
        self.model = model
        self.defaults = defaults
    }

    func withToolRegistry(_ toolRegistry: ToolRegistryProtocol, trustedInstructions: String?) -> PCCAIService {
        PCCAIService(
            toolRegistry: toolRegistry,
            skillRegistry: skillRegistry,
            trustedInstructions: trustedInstructions,
            model: model,
            defaults: defaults
        )
    }

    // MARK: - Availability

    /// 当前不可用原因；可用时为 nil。
    var unavailableFailure: PCCFailure? {
        switch model.availability {
        case .available:
            return nil
        case .unavailable(let reason):
            return Self.failure(for: reason)
        }
    }

    static func failure(for reason: PrivateCloudComputeLanguageModel.Availability.UnavailableReason) -> PCCFailure {
        switch reason {
        case .deviceNotEligible: return .deviceNotEligible
        case .systemNotReady: return .systemNotReady
        @unknown default: return .systemNotReady
        }
    }

    /// 把 Foundation Models 的错误映射为 `PCCFailure`；与请求内容有关的错误（如安全拦截、上下文超限）返回 nil。
    static func failure(from error: Error) -> PCCFailure? {
        switch error {
        case let error as PrivateCloudComputeLanguageModel.Error:
            switch error {
            case .quotaLimitReached(let info): return .quotaLimitReached(resetDate: info.resetDate)
            case .networkFailure: return .networkFailure
            case .serviceUnavailable: return .serviceUnavailable
            @unknown default: return .serviceUnavailable
            }
        case LanguageModelError.rateLimited(let info):
            return .rateLimited(resetDate: info.resetDate)
        case LanguageModelError.timeout:
            return .timeout
        // 没有人停止任务，请求却被取消，是系统自己中断的
        case is CancellationError:
            return .serviceUnavailable
        // 模型什么都没说时，框架也报「内容不支持」，里面最多只有它这次的思考
        case LanguageModelError.unsupportedTranscriptContent(let info) where info.unsupportedContent.allSatisfy(PCCTranscriptMapper.isReasoning):
            return .unusableReply
        case is GeneratedContent.ParsingError:
            return .unusableReply
        default:
            return untypedFailure(from: error as NSError)
        }
    }

    /// 很多错误没有公开的类型，都写成同一种 `NSError`，真正的原因在 `underlyingErrors` 里。
    private static func untypedFailure(from error: NSError) -> PCCFailure? {
        guard error.domain == "FoundationModels.LanguageModelError", error.code == -1 else { return nil }
        let cause = error.underlyingErrors.map { $0 as NSError }.first { $0.domain.hasSuffix(".GenerativeError") }
        // 百万位以上是大类
        switch cause?.code ?? 0 {
        case 5_040_000: return .timeout
        case 12_000_000..<13_000_000: return .unusableReply
        // 提示词、工具、文档或输出结构不被接受，再发一次也一样
        case 4_000_000..<5_000_000, 6_000_000..<8_000_000, 11_000_000..<12_000_000: return nil
        default: return .serviceUnavailable
        }
    }

    /// 换成上层认识的错误：PCC 自身的故障由路由决定重试还是改用自有端点；上下文超限写成 `AIServiceError`，
    /// 上层会压缩历史再试；其他错误原样交出。
    /// 模拟器里所有错误都没有类型，超限和限流看起来一样，都算 PCC 自身的故障。
    static func reported(_ error: Error) -> Error {
        #if DEBUG
        print("[PCCAIService] \(error)")
        #endif
        if let failure = failure(from: error) { return PCCServiceError(failure: failure) }
        guard case .contextSizeExceeded = error as? LanguageModelError else { return error }
        return AIServiceError.apiError(statusCode: 413, message: String(
            localized: "This conversation is too long for Private Cloud Compute. Clear the context and try again.",
            bundle: LanguageSettings.currentBundle
        ))
    }

    /// 用户思考力度 → PCC 推理级别；「模型默认」不指定。
    static func reasoningLevel(for level: AIThinkingLevel) -> ContextOptions.ReasoningLevel? {
        switch level {
        case .modelDefault: return nil
        case .low: return .light
        case .medium: return .moderate
        case .high: return .deep
        }
    }

    // MARK: - Streaming API

    func sendMessageStreaming(_ message: String, conversationHistory: [Message], serverContext: String, serverID: UUID?, permissionLevel: PermissionLevel, serverName: String, serverCapabilities: ServerCapabilities) -> AsyncStream<StreamingDelta> {
        makeStream(
            prompt: message,
            history: conversationHistory,
            serverContext: serverContext,
            permissionLevel: permissionLevel,
            serverName: serverName,
            serverCapabilities: serverCapabilities
        )
    }

    // 与 UserAIService 一致：工具结果已由调用方写入 `conversationHistory`（`.command` 消息）。
    func sendToolResultStreaming(_ result: String, forToolCall: ToolCall, conversationHistory: [Message], serverContext: String, serverID: UUID?, permissionLevel: PermissionLevel, serverName: String, serverCapabilities: ServerCapabilities) -> AsyncStream<StreamingDelta> {
        makeStream(
            prompt: Self.toolContinuationPrompt,
            history: conversationHistory,
            serverContext: serverContext,
            permissionLevel: permissionLevel,
            serverName: serverName,
            serverCapabilities: serverCapabilities
        )
    }

    func estimateRequestOverheadTokens(serverContext: String, permissionLevel: PermissionLevel, serverName: String, serverCapabilities: ServerCapabilities) -> Int {
        let estimator = TokenEstimator()
        var tokens = estimator.estimateTokens(systemPrompt(serverContext: serverContext, permissionLevel: permissionLevel, serverName: serverName))
        let definitions = toolRegistry.openAIToolDefinitions(capabilities: serverCapabilities)
        if let data = try? JSONSerialization.data(withJSONObject: definitions),
           let json = String(data: data, encoding: .utf8) {
            tokens += estimator.estimateTokens(json)
        }
        return tokens
    }

    private func systemPrompt(serverContext: String, permissionLevel: PermissionLevel, serverName: String) -> String {
        SystemPromptBuilder.build(
            serverName: serverName,
            serverContext: serverContext,
            tools: toolRegistry.tools,
            permissionLevel: permissionLevel,
            skillSummaries: skillRegistry.skillSummaries,
            trustedInstructions: trustedInstructions
        )
    }

    private func makeStream(
        prompt: String,
        history: [Message],
        serverContext: String,
        permissionLevel: PermissionLevel,
        serverName: String,
        serverCapabilities: ServerCapabilities
    ) -> AsyncStream<StreamingDelta> {
        AsyncStream { continuation in
            let task = Task {
                await self.run(
                    prompt: prompt,
                    history: history,
                    serverContext: serverContext,
                    permissionLevel: permissionLevel,
                    serverName: serverName,
                    serverCapabilities: serverCapabilities,
                    continuation: continuation
                )
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(
        prompt: String,
        history: [Message],
        serverContext: String,
        permissionLevel: PermissionLevel,
        serverName: String,
        serverCapabilities: ServerCapabilities,
        continuation: AsyncStream<StreamingDelta>.Continuation
    ) async {
        if let failure = unavailableFailure {
            continuation.yield(.error(PCCServiceError(failure: failure)))
            return
        }
        await refreshContextSizeCache()

        let tools = PCCToolProxy.proxies(
            fromOpenAIDefinitions: toolRegistry.openAIToolDefinitions(capabilities: serverCapabilities)
        )
        let messages = MessageBuilder.build(
            from: history,
            options: MessageBuilderOptions(
                includeReasoningOnToolCallMessages: false,
                includeReasoningOnPlainAssistantMessages: false,
                includeAnthropicThinkingBlocks: false
            )
        )
        let entries = PCCTranscriptMapper.transcriptEntries(
            instructions: systemPrompt(serverContext: serverContext, permissionLevel: permissionLevel, serverName: serverName),
            toolDefinitions: tools.map { Transcript.ToolDefinition(tool: $0) },
            messages: messages
        )
        let session = LanguageModelSession(model: model, tools: tools, transcript: Transcript(entries: entries))
        let thinking = AIThinkingLevel(rawValue: defaults.string(forKey: "aiThinkingLevel") ?? "") ?? .modelDefault
        await Self.stream(session, prompt: prompt, reasoningLevel: Self.reasoningLevel(for: thinking), to: continuation)
    }

    /// 发出请求，把会话产出的内容换成 `StreamingDelta`。
    static func stream(
        _ session: LanguageModelSession,
        prompt: String,
        reasoningLevel: ContextOptions.ReasoningLevel?,
        to continuation: AsyncStream<StreamingDelta>.Continuation
    ) async {
        // 工具被拦下后，会话默认退回请求之前的记录，那里只有以前执行过的调用。
        // 所以要保留记录，并且只看这次新增的部分。
        session.transcriptErrorHandlingPolicy = .preserveTranscript
        let historyCount = session.transcript.count
        let stream = session.streamResponse(
            to: Prompt(prompt),
            options: GenerationOptions(),
            contextOptions: ContextOptions(reasoningLevel: reasoningLevel)
        )

        var emittedText = ""
        var emittedReasoning = ""
        var lastUsage: LanguageModelSession.Usage?
        do {
            for try await snapshot in stream {
                let reasoning = PCCTranscriptMapper.reasoningText(in: snapshot.transcriptEntries)
                if let delta = PCCStreamDiff.delta(previous: emittedReasoning, current: reasoning) {
                    continuation.yield(.reasoning(delta))
                    emittedReasoning = reasoning
                }
                let text = snapshot.content
                if let delta = PCCStreamDiff.delta(previous: emittedText, current: text) {
                    continuation.yield(.content(delta))
                    emittedText = text
                }
                lastUsage = snapshot.usage
            }
            // 正常结束，却没有正文。调用工具时不会走到这里
            guard !emittedText.isEmpty else {
                continuation.yield(.error(PCCServiceError(failure: .unusableReply)))
                return
            }
        } catch let error as LanguageModelSession.ToolCallError where error.underlyingError is PCCToolInterception {
            // 模型请求调用工具：取出这次的全部调用，交回上层执行。
            // 会话有了正文才产出快照，没说话就直接调用时，思考内容也只在记录里。
            let entries = session.transcript.dropFirst(historyCount)
            if let delta = PCCStreamDiff.delta(previous: emittedReasoning, current: PCCTranscriptMapper.reasoningText(in: entries)) {
                continuation.yield(.reasoning(delta))
            }
            for call in PCCTranscriptMapper.toolCalls(from: PCCTranscriptMapper.toolCalls(in: entries), responseID: UUID().uuidString) {
                continuation.yield(.toolCall(call))
            }
        } catch _ where Task.isCancelled {
            return
        } catch {
            continuation.yield(.error(reported(error)))
            return
        }
        yieldUsage(lastUsage, into: continuation)
        continuation.yield(.done)
    }

    private static func yieldUsage(_ usage: LanguageModelSession.Usage?, into continuation: AsyncStream<StreamingDelta>.Continuation) {
        guard let usage else { return }
        continuation.yield(.usage(StreamingTokenUsage(
            inputTokens: usage.input.totalTokenCount,
            outputTokens: usage.output.totalTokenCount,
            cacheReadInputTokens: usage.input.cachedTokenCount
        )))
    }

    /// 读取系统报告的 PCC 上下文窗口并缓存，供压缩预算使用。
    private func refreshContextSizeCache() async {
        if let size = try? await model.contextSize {
            AIProviderSettings.storePCCContextSize(size, defaults: defaults)
        }
    }

    // MARK: - Non-streaming

    /// 不使用 `maxTokens`：到了 `maximumResponseTokens` 时系统只截断、不报错，看不出回复是否完整。
    /// 不设上限时，写满上下文窗口会报错，不会把半截的交接说明当成完整的。
    func sendSimpleMessage(_ prompt: String, maxTokens: Int) async throws -> String {
        if let failure = unavailableFailure { throw PCCServiceError(failure: failure) }
        do {
            return try await LanguageModelSession(model: model)
                .respond(to: Prompt(prompt), options: GenerationOptions(temperature: 0.3)).content
        } catch {
            throw Self.reported(error)
        }
    }
}

/// PCCStreamDiff：Foundation Models 流产出累计快照，这里换算为增量。
nonisolated enum PCCStreamDiff {
    /// 返回 `current` 相对 `previous` 的新增部分；无新增或内容被改写（非前缀扩展）时返回 nil。
    /// 按编码比较，不按字符：快照可能停在一个表情中间，先到「⚠」，再到「⚠️」。这在 Swift 里是两个不同的字符，
    /// 按字符比较时，后面的内容会全部丢掉。
    static func delta(previous: String, current: String) -> String? {
        let old = previous.utf8, new = current.utf8
        guard new.count > old.count, new.starts(with: old) else { return nil }
        return String(new.dropFirst(old.count))
    }
}
