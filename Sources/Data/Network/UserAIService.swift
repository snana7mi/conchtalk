/// 文件说明：UserAIService，按用户配置的接口请求 AI 模型。
import Foundation

/// UserAIService：
/// `AIServiceProtocol` 的实现：读取设置，把会话历史和系统提示词组成请求，交给 `AIRequestExecutor` 发送。
/// 请求直接发往用户填写的地址，不经过其他转发层。
nonisolated final class UserAIService: AIServiceProtocol, @unchecked Sendable {
    private let keychainService: KeychainServiceProtocol
    private let toolRegistry: ToolRegistryProtocol
    private let skillRegistry: any SkillLookingUp
    /// App 内置的可信角色说明，仅供受限 subagent 使用。
    private let trustedInstructions: String?
    private let executor: AIRequestExecutor

    /// 初始化 AI 服务客户端。
    /// - Parameters:
    ///   - keychainService: 凭据服务，用于安全存储和读取 API Key。
    ///   - toolRegistry: 工具注册表，用于注入 `tools` 定义与系统提示词。
    init(
        keychainService: KeychainServiceProtocol,
        toolRegistry: ToolRegistryProtocol,
        skillRegistry: any SkillLookingUp,
        trustedInstructions: String? = nil,
        executor: AIRequestExecutor = AIRequestExecutor(session: URLSession(configuration: .default))
    ) {
        self.keychainService = keychainService
        self.toolRegistry = toolRegistry
        self.skillRegistry = skillRegistry
        self.trustedInstructions = trustedInstructions
        self.executor = executor
    }

    /// 创建一个共享相同用户 API 配置、但使用不同工具定义的 AI 服务视图。
    /// 子 agent 使用受限工具表时需要同时限制「模型可见 schema」与「执行侧 registry」。
    func withToolRegistry(
        _ toolRegistry: ToolRegistryProtocol,
        trustedInstructions: String? = nil
    ) -> UserAIService {
        UserAIService(
            keychainService: keychainService,
            toolRegistry: toolRegistry,
            skillRegistry: skillRegistry,
            trustedInstructions: trustedInstructions,
            executor: executor
        )
    }

    /// 读取用户当前的接口设置。每次请求都重新读取，改了设置立即生效。
    private func currentConfig() throws -> AIRequestConfig {
        let settings = AISettings.load(keychainService: keychainService)
        let endpoint = settings.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelName = settings.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !settings.apiKey.isEmpty else { throw AIServiceError.apiKeyMissing }
        guard !endpoint.isEmpty else { throw AIServiceError.endpointMissing }
        guard !modelName.isEmpty else { throw AIServiceError.modelMissing }

        let strategy: any APIFormatStrategy = switch settings.apiFormat {
        case .openAI:
            OpenAIFormatStrategy(reasoningEffort: settings.thinkingLevel.effortValue)
        case .openAIResponses:
            OpenAIResponsesFormatStrategy(reasoningEffort: settings.thinkingLevel.effortValue)
        case .anthropic:
            AnthropicFormatStrategy(
                automaticPromptCaching: AnthropicFormatStrategy.supportsAutomaticPromptCaching(endpointURL: endpoint),
                maxOutputTokens: settings.resolvedMaxOutputTokens(),
                thinkingLevel: settings.thinkingLevel
            )
        case .gemini:
            GeminiFormatStrategy(thinkingEffort: settings.thinkingLevel.effortValue)
        }
        return AIRequestConfig(
            format: settings.apiFormat, endpoint: endpoint, apiKey: settings.apiKey, modelName: modelName, strategy: strategy
        )
    }

    // MARK: - 对话

    /// 流式发送用户消息并持续产出 `StreamingDelta`。`conversationHistory` 不含这条消息。
    /// - Returns: 不抛错的 `AsyncStream`；错误通过 `.error` 事件传递。
    func sendMessageStreaming(_ message: String, conversationHistory: [Message], serverContext: String, serverID: UUID? = nil, permissionLevel: PermissionLevel = .standard, serverName: String = "AI Assistant", serverCapabilities: ServerCapabilities = .unknown) -> AsyncStream<StreamingDelta> {
        stream(
            history: conversationHistory, newUserMessage: message, serverContext: serverContext,
            permissionLevel: permissionLevel, serverName: serverName, serverCapabilities: serverCapabilities
        )
    }

    /// 把工具结果交给模型。结果已经在 `conversationHistory` 里，另外两个参数用不到。
    func sendToolResultStreaming(_ result: String, forToolCall toolCall: ToolCall, conversationHistory: [Message], serverContext: String, serverID: UUID? = nil, permissionLevel: PermissionLevel = .standard, serverName: String = "AI Assistant", serverCapabilities: ServerCapabilities = .unknown) -> AsyncStream<StreamingDelta> {
        stream(
            history: conversationHistory, newUserMessage: nil, serverContext: serverContext,
            permissionLevel: permissionLevel, serverName: serverName, serverCapabilities: serverCapabilities
        )
    }

    private func stream(
        history: [Message],
        newUserMessage: String?,
        serverContext: String,
        permissionLevel: PermissionLevel,
        serverName: String,
        serverCapabilities: ServerCapabilities
    ) -> AsyncStream<StreamingDelta> {
        AsyncStream { continuation in
            let task = Task {
                defer { continuation.finish() }
                do {
                    let config = try currentConfig()
                    let systemPrompt = systemPrompt(
                        serverContext: serverContext, permissionLevel: permissionLevel, serverName: serverName
                    )
                    var options = MessageBuilderOptions(config: config)
                    // 新问题还没放进历史时，历史里全是已经结束的轮次
                    options.lastTurnIsOpen = newUserMessage == nil
                    let request = AIRequest(config: config, options: options) { options in
                        [["role": "system", "content": systemPrompt]]
                            + MessageBuilder.build(from: history, options: options)
                            + (newUserMessage.map { [["role": "user", "content": $0]] } ?? [])
                    }
                    await executor.stream(
                        request, toolDefinitions: toolRegistry.openAIToolDefinitions(capabilities: serverCapabilities), to: continuation
                    )
                } catch {
                    continuation.yield(.error(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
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

    /// 按实际发送的 system prompt 与工具定义估算固定请求开销。
    func estimateRequestOverheadTokens(
        serverContext: String,
        permissionLevel: PermissionLevel,
        serverName: String,
        serverCapabilities: ServerCapabilities
    ) -> Int {
        let estimator = TokenEstimator()
        let prompt = systemPrompt(serverContext: serverContext, permissionLevel: permissionLevel, serverName: serverName)
        var tokens = estimator.estimateTokens(prompt)

        let definitions = toolRegistry.openAIToolDefinitions(capabilities: serverCapabilities)
        if let data = try? JSONSerialization.data(withJSONObject: definitions) {
            tokens += estimator.estimateTokens(String(decoding: data, as: UTF8.self))
        }
        return tokens
    }

    // MARK: - 后台请求

    /// 使用轻量级非流式请求，从最近消息中提取三层记忆总结。
    func generateMemorySummary(
        recentMessages: [Message],
        existingConversationMemory: String?,
        existingServerMemory: String?,
        existingGlobalMemory: String?
    ) async throws -> MemorySummaryResult {
        let messages = AIAuxiliaryService.memorySummaryMessages(
            recentMessages: recentMessages,
            existingConversationMemory: existingConversationMemory,
            existingServerMemory: existingServerMemory,
            existingGlobalMemory: existingGlobalMemory
        )
        return AIAuxiliaryService.parseMemorySummary(from: try await complete(messages, maxTokens: 1_000))
    }

    /// 发送简单的非流式 AI 请求，返回文本回复。
    /// 适用于记忆提取、简单摘要等不需要流式输出的场景。
    func sendSimpleMessage(_ prompt: String) async throws -> String {
        try await sendSimpleMessage(prompt, maxTokens: 1_000)
    }

    func sendSimpleMessage(_ prompt: String, maxTokens: Int) async throws -> String {
        try await complete([["role": "user", "content": prompt]], maxTokens: maxTokens)
    }

    private func complete(_ messages: [[String: Any]], maxTokens: Int) async throws -> String {
        let config = try currentConfig()
        let request = AIRequest(config: config, options: MessageBuilderOptions(config: config)) { _ in messages }
        return try await executor.complete(request, maxTokens: maxTokens)
    }
}
