/// 文件说明：ExecuteNaturalLanguageCommandUseCase，负责编排自然语言指令在 AI 与工具之间的多轮执行闭环。
import Foundation

/// ExecuteNaturalLanguageCommandUseCase：
/// 将自然语言请求转为可执行步骤，按「AI 回复 -> 工具调用 -> 回填结果」循环推进，
/// 直到得到最终答案或达到安全迭代上限。
nonisolated final class ExecuteNaturalLanguageCommandUseCase: @unchecked Sendable {
    /// LocalizedTexts：
    /// 用例内系统提示文案的可注入本地化文本集合，避免 Domain 层依赖具体语言设置实现。
    struct LocalizedTexts: Sendable {
        let userRejectedCommand: String
        let commandDeniedByPolicy: @Sendable (String) -> String

        init(
            userRejectedCommand: String,
            commandDeniedByPolicy: @escaping @Sendable (String) -> String = { command in
                String(
                    localized: "Blocked: \(command) matches this server's deny list and was not run.",
                    bundle: LanguageSettings.currentBundle
                )
            }
        ) {
            self.userRejectedCommand = userRejectedCommand
            self.commandDeniedByPolicy = commandDeniedByPolicy
        }

        static let english = LocalizedTexts(
            userRejectedCommand: "User rejected this command"
        )
    }

    private let aiService: AIServiceProtocol
    private let sshClient: SSHClientProtocol
    private let toolRegistry: ToolRegistryProtocol

    /// 当前服务器 ID，注入到工具参数中供终端工具等使用。
    let serverID: UUID?
    /// 当前生效的操作权限等级。
    let permissionLevel: PermissionLevel
    /// 注入的本地化文案。
    private let localizedTexts: LocalizedTexts
    /// agentic loop 最大迭代轮数（默认 50；子 agent 注入更小值以更快收敛）。
    private let maxIterations: Int

    /// 授权策略协作者：确认前查询自动放行、提供最窄建议规则、持久化/会话信任。
    /// - Note: 默认 `NoOpApprovalPolicy`（永远弹窗、不记忆），生产环境注入真实 `ApprovalPolicyStore`。
    let approvalPolicyStore: ApprovalPolicyProviding
    /// 写操作预览协作者：确认前构建 Diff/影响预览。
    let approvalPreviewBuilder: ApprovalPreviewProviding

    /// 上下文组装器（可选）：组装 system prompt + 记忆 + 历史消息，估算 token 并标记是否需要压缩。
    var contextBuilder: ContextBuilder?
    /// 上下文压缩器（可选）：Memory Flush + 摘要生成，在 token 接近上限时裁剪历史。
    var contextCompactor: ContextCompactor?
    /// 上下文最大 token 数，与 contextBuilder/contextCompactor 配合使用。
    var maxContextTokens: Int = 100_000

    /// 工具调用需要用户确认时触发（通常用于危险操作二次确认）。
    /// - Note: 未设置时默认按拒绝处理。
    var onToolCallNeedsConfirmation: (@Sendable (ConfirmationRequest) async -> CommandApproval)?
    /// AI 通过 `suggest_agent_connection` 工具建议连接编码代理时触发。
    /// - Parameter preferredAgent: AI 建议的代理类型（可为 nil）。
    /// - Returns: 用户的选择结果。
    var onAgentConnectionSuggested: (@Sendable (_ preferredAgent: String?, _ cwd: String?, _ directories: [String]?, _ homePath: String?) async -> AgentConnectionResult)?
    /// subagent 编排器（注入后启用 `dispatch_subagent` 拦截分支）。
    /// - Note: 未注入时该工具会被回填一句 ERROR，让模型自行收敛而非崩溃。
    var subagentRunner: SubagentRunning?
    /// 产生中间消息（如工具执行结果）时回调给 UI。
    /// - Side Effects: 调用方通常会据此立即更新消息列表。
    var onIntermediateMessage: (@MainActor @Sendable (Message) -> Void)?
    /// 流式推理文本回调（传递当前累积全文，而非增量）。
    var onReasoningUpdate: (@MainActor @Sendable (String) -> Void)?
    /// 流式正文文本回调（传递当前累积全文，而非增量）。
    var onContentUpdate: (@MainActor @Sendable (String) -> Void)?
    /// 工具执行过程中实时输出回调（累积文本）。
    /// - Note: 当工具支持流式执行时，每收到一块输出就会携带完整已累积文本回调，供 UI 实时展示。
    var onToolOutputUpdate: (@MainActor @Sendable (String) -> Void)?
    /// ACP 编码代理流式事件批量回调（已在后台完成 JSON 解码）。
    /// 与 150ms 文本节流窗口对齐，每个窗口内解析出的事件一次性推送。
    var onAgentStreamEvents: (@MainActor @Sendable ([AgentStreamEvent]) -> Void)?
    /// 上下文压缩状态变化回调。`true` = 压缩开始，`false` = 压缩结束（AI 回复已开始）。
    var onContextCompressing: (@MainActor @Sendable (Bool) -> Void)?

    /// 服务器名称，用于 AI 身份标识。
    var serverName: String = "AI Assistant"

    /// 用户附带的文件附件，在工具执行时注入到参数中。
    var attachments: [FileAttachment] = []

    /// 本次执行过程中是否有 `.needsConfirmation` 级别的工具调用被批准并执行。
    /// 由 TaskExecutionCoordinator 读取，用于判断是否需要刷新系统环境探测结果。
    /// 安全性：写入发生在 execute() 内部，读取发生在 execute() 返回后，天然顺序访问。
    var hadWriteOperations = false


    /// 初始化用例并注入执行链路依赖。
    /// - Parameters:
    ///   - aiService: AI 服务抽象，负责生成文本或工具调用。
    ///   - sshClient: SSH 客户端，供工具执行远端命令。
    ///   - toolRegistry: 工具注册表，用于按名称查找工具实现。
    init(
        aiService: AIServiceProtocol,
        sshClient: SSHClientProtocol,
        toolRegistry: ToolRegistryProtocol,
        serverID: UUID? = nil,
        permissionLevel: PermissionLevel = .standard,
        localizedTexts: LocalizedTexts = .english,
        maxIterations: Int = 50,
        approvalPolicyStore: ApprovalPolicyProviding = NoOpApprovalPolicy(),
        approvalPreviewBuilder: ApprovalPreviewProviding = ApprovalPreviewBuilder()
    ) {
        self.aiService = aiService
        self.sshClient = sshClient
        self.toolRegistry = toolRegistry
        self.serverID = serverID
        self.permissionLevel = permissionLevel
        self.localizedTexts = localizedTexts
        self.maxIterations = maxIterations
        self.approvalPolicyStore = approvalPolicyStore
        self.approvalPreviewBuilder = approvalPreviewBuilder
    }

    /// 执行自然语言指令主流程。
    /// - Parameters:
    ///   - userMessage: 用户最新输入。
    ///   - conversationHistory: 进入本轮前的历史消息。
    ///   - serverContext: 服务器上下文（主机、账号、系统等）。
    /// - Returns: 本轮新增消息（assistant/command/system），用于追加到会话。
    /// - Throws: 当 AI 流式请求失败、流中返回错误事件或上游服务异常时抛出。
    /// - Important: 内部最多执行 `maxIterations` 轮 agentic loop（默认 50，子 agent 可注入更小值），避免无限工具循环。
    /// - Side Effects:
    ///   - 可能触发用户审批回调、流式文本回调和中间消息回调。
    ///   - 可能通过工具执行远端命令并产生外部系统副作用。
    /// - Error Handling:
    ///   - 工具不存在、参数解析失败、工具执行失败、审批拒绝、安全禁止等分支不会抛出，
    ///     而是生成系统/命令消息回填给模型后继续循环。
    /// 过滤掉最后一个 contextBreak 之前的所有消息，仅保留断点之后的内容。
    /// 若不存在 contextBreak，则返回全部消息。
    static func filterAfterLastContextBreak(_ messages: [Message]) -> [Message] {
        guard let lastBreakIndex = messages.lastIndex(where: { $0.systemMessageType == .contextBreak }) else {
            return messages
        }
        return Array(messages.suffix(from: messages.index(after: lastBreakIndex)))
    }

    func execute(userMessage: String, conversationHistory: [Message], serverContext: String) async throws -> [Message] {
        var newMessages: [Message] = []
        // 防御：同一实例被复用时不得消费上一次执行遗留的并行预执行结果
        prefetchedResults.removeAll()

        // 获取服务器能力，用于过滤 AI 可见的工具列表
        let capabilities = await sshClient.serverCapabilities

        // 上下文断点过滤：仅保留最后一个 contextBreak 之后的消息
        let filteredHistory = Self.filterAfterLastContextBreak(conversationHistory)

        // 记忆已由 TaskExecutionContextFactory 注入 serverContext。这里直接按 AIService
        // 实际发送的 system prompt + tool schemas 估算，避免再次读取/重复计算同一份记忆。
        var history = filteredHistory
        if let builder = contextBuilder, let serverID {
            let fixedTokens = aiService.estimateRequestOverheadTokens(
                serverContext: serverContext,
                permissionLevel: permissionLevel,
                serverName: serverName,
                serverCapabilities: capabilities
            )
            let (estimatedTokens, needsCompaction) = builder.estimateCompactionNeed(
                fixedTokens: fixedTokens,
                messages: filteredHistory,
                maxContextTokens: maxContextTokens
            )
            if needsCompaction, let compactor = contextCompactor {
                // 通知 UI 压缩开始
                await onContextCompressing?(true)
                if let compactionResult = await compactor.compactIfNeeded(
                    serverID: serverID,
                    messages: filteredHistory,
                    maxContextTokens: maxContextTokens,
                    currentTokens: estimatedTokens
                ) {
                    history = compactionResult.compactedMessages
                }
                // 通知 UI 压缩结束
                await onContextCompressing?(false)
            }
        }

        // Send user message to AI via streaming
        var response = try await sendWithStreaming { [history, capabilities] in
            self.aiService.sendMessageStreaming(userMessage, conversationHistory: history, serverContext: serverContext, serverID: self.serverID, permissionLevel: self.permissionLevel, serverName: self.serverName, serverCapabilities: capabilities)
        }

        // 第一次请求由 sendMessageStreaming 附上用户这条消息；之后的请求只带 history，
        // 不补上的话，模型执行完第一个工具就看不到用户问的是什么。
        history.append(Message(role: .user, content: userMessage))

        // Agentic loop
        var iteration = 0
        while iteration < maxIterations {
            try Task.checkCancellation()
            iteration += 1

            switch response {
            case .text(let text, let reasoning):
                let assistantMsg = Message(role: .assistant, content: text, reasoningContent: reasoning)
                newMessages.append(assistantMsg)
                await onIntermediateMessage?(assistantMsg)
                return newMessages // Done!

            case .toolCall(let toolCall, let reasoning):
                // Each round's reasoning is attached to its own message
                let roundReasoning = reasoning

                // MARK: 输出被 max_tokens 截断的工具调用
                // 参数 JSON 不完整，不能执行也不应询问审批；把原因作为工具结果回填，让模型拆小后重试。
                if toolCall.isTruncated {
                    let truncatedOutput = Self.truncatedToolCallOutput
                    let cmdMsg = Message(
                        role: .command,
                        content: toolCall.explanation,
                        toolCall: toolCall,
                        toolOutput: truncatedOutput,
                        reasoningContent: roundReasoning
                    )
                    newMessages.append(cmdMsg)
                    history.append(cmdMsg)
                    await onIntermediateMessage?(cmdMsg)
                    response = try await nextResponseAfterToolResult(
                        output: truncatedOutput, toolCall: toolCall, history: &history, serverContext: serverContext, serverCapabilities: capabilities
                    )
                    continue
                }

                // MARK: suggest_agent_connection 拦截
                if toolCall.toolName == "suggest_agent_connection" {
                    let interceptResult = await SpecialToolHandler.handleSuggestAgentConnection(
                        toolCall: toolCall,
                        reasoning: roundReasoning,
                        callback: { [onAgentConnectionSuggested] agent, cwd, dirs, home in
                            await onAgentConnectionSuggested?(agent, cwd, dirs, home) ?? .cancelled
                        }
                    )
                    for msg in interceptResult.constructedMessages {
                        newMessages.append(msg)
                        history.append(msg)
                        await onIntermediateMessage?(msg)
                    }
                    switch interceptResult.interceptResult {
                    case .continueLoop(let output):
                        response = try await nextResponseAfterToolResult(
                            output: output, toolCall: toolCall, history: &history, serverContext: serverContext, serverCapabilities: capabilities
                        )
                        continue
                    case .exitLoop:
                        return newMessages
                    }
                }

                // MARK: dispatch_subagent 拦截
                // 与 suggest_agent_connection 同属特殊工具拦截：派生子 agent 执行，落结论卡 + 回填汇总文本。
                if toolCall.toolName == DispatchSubagentTool.toolName {
                    // strict 模式下 safe 工具也需确认；特殊工具拦截发生在通用 ToolSafetyGate 前，
                    // 因此这里显式应用同一权限映射，避免绕过全局确认策略。
                    if permissionLevel.effectiveSafetyLevel(.safe) == .needsConfirmation {
                        let request = ConfirmationRequest(toolCall: toolCall, preview: nil,
                                                          suggestedRule: nil, canRemember: false)
                        let approval = await onToolCallNeedsConfirmation?(request) ?? .denied
                        guard approval != .denied else {
                            let deniedOutput = "DENIED: User rejected this subagent dispatch. Acknowledge the denial briefly and ask how to proceed."
                            let deniedMsg = Message(
                                role: .system,
                                content: localizedTexts.userRejectedCommand,
                                toolCall: toolCall,
                                reasoningContent: roundReasoning,
                                systemMessageType: .commandDenied
                            )
                            newMessages.append(deniedMsg)
                            history.append(deniedMsg)
                            await onIntermediateMessage?(deniedMsg)

                            let toolResult = Message(
                                role: .command,
                                content: toolCall.explanation,
                                toolCall: toolCall,
                                toolOutput: deniedOutput,
                                reasoningContent: roundReasoning
                            )
                            history.append(toolResult)
                            pendingToolCalls.removeAll()
                            response = try await nextResponseAfterToolResult(
                                output: deniedOutput, toolCall: toolCall, history: &history, serverContext: serverContext, serverCapabilities: capabilities
                            )
                            continue
                        }
                    }

                    let dispatchOutput: String
                    if let subagentRunner {
                        let dispatch = await SubagentDispatchHandler.handle(
                            toolCall: toolCall, reasoning: roundReasoning, runner: subagentRunner
                        )
                        // 每个子 agent 结论作为 UI 卡片落入会话；不加入当前模型 history，
                        // 防止同一个 dispatch_subagent tool_call_id 被多次作为 tool result 发送。
                        for msg in dispatch.messages {
                            newMessages.append(msg)
                            await onIntermediateMessage?(msg)
                        }
                        dispatchOutput = dispatch.output
                    } else {
                        // runner 未注入（如无可用角色 / 装配未启用）：回填 ERROR 让模型自行收敛，不挂起。
                        dispatchOutput = "ERROR: subagent runner is not available in this context."
                    }

                    let toolResult = Message(
                        role: .command,
                        content: toolCall.explanation,
                        toolCall: toolCall,
                        toolOutput: dispatchOutput,
                        reasoningContent: roundReasoning
                    )
                    history.append(toolResult)
                    // 汇总文本作为唯一模型可见 tool result 回填给主模型，进入下一轮。
                    response = try await nextResponseAfterToolResult(
                        output: dispatchOutput, toolCall: toolCall, history: &history, serverContext: serverContext, serverCapabilities: capabilities
                    )
                    continue
                }

                // MARK: update_plan 拦截
                // 纯展示工具，无远端副作用：不走审批（严格模式下也不弹窗），落计划卡片后继续。
                if toolCall.toolName == UpdatePlanTool.toolName,
                   toolRegistry.tool(named: toolCall.toolName) != nil {
                    let output: String
                    switch AgentPlanUpdate.parse((try? toolCall.decodedArguments()) ?? [:]) {
                    case .success(let update): output = update.modelAcknowledgement
                    case .failure(let error): output = "ERROR: \(error.message)"
                    }
                    let planMsg = Message(role: .command, content: toolCall.explanation, toolCall: toolCall, toolOutput: output, reasoningContent: roundReasoning)
                    newMessages.append(planMsg)
                    history.append(planMsg)
                    await onIntermediateMessage?(planMsg)
                    response = try await nextResponseAfterToolResult(
                        output: output, toolCall: toolCall, history: &history, serverContext: serverContext, serverCapabilities: capabilities
                    )
                    continue
                }

                // MARK: ask_user 拦截
                // 落问题卡片（可点选项）并结束本轮；用户的回答作为下一条用户消息进入下一轮。
                if toolCall.toolName == AskUserTool.toolName,
                   toolRegistry.tool(named: toolCall.toolName) != nil {
                    guard let question = UserQuestion.parse((try? toolCall.decodedArguments()) ?? [:]) else {
                        let output = "ERROR: 'question' must be a non-empty string."
                        let errorMsg = Message(role: .command, content: toolCall.explanation, toolCall: toolCall, toolOutput: output, reasoningContent: roundReasoning)
                        newMessages.append(errorMsg)
                        history.append(errorMsg)
                        await onIntermediateMessage?(errorMsg)
                        response = try await nextResponseAfterToolResult(
                            output: output, toolCall: toolCall, history: &history, serverContext: serverContext, serverCapabilities: capabilities
                        )
                        continue
                    }
                    let questionMsg = Message(role: .command, content: question.question, toolCall: toolCall, toolOutput: question.modelAcknowledgement, reasoningContent: roundReasoning)
                    newMessages.append(questionMsg)
                    await onIntermediateMessage?(questionMsg)
                    // 同一响应中排在提问之后的调用不再执行（它们依赖用户的回答）。
                    pendingToolCalls.removeAll()
                    return newMessages
                }

                // 错误分支：工具未注册，回填错误给模型并继续下一轮。
                guard let tool = toolRegistry.tool(named: toolCall.toolName) else {
                    let errorMsg = Message(role: .system, content: "Unknown tool: \(toolCall.toolName)")
                    newMessages.append(errorMsg)
                    history.append(errorMsg)
                    await onIntermediateMessage?(errorMsg)

                    response = try await nextResponseAfterToolResult(
                        output: "ERROR: Unknown tool '\(toolCall.toolName)'",
                        toolCall: toolCall, history: &history, serverContext: serverContext, serverCapabilities: capabilities
                    )
                    continue
                }

                // 错误分支：工具参数无法解码，回填参数错误并继续下一轮。
                var arguments: [String: Any]
                do {
                    arguments = try toolCall.decodedArguments()
                    // 注入 serverID 供终端工具等使用（以 _ 前缀标识内部参数）
                    if let serverID {
                        arguments["_serverID"] = serverID.uuidString
                    }
                    if !attachments.isEmpty {
                        arguments["_attachments"] = attachments
                    }
                } catch {
                    let errorMsg = Message(role: .system, content: "Failed to decode arguments for \(toolCall.toolName)")
                    newMessages.append(errorMsg)
                    history.append(errorMsg)

                    response = try await nextResponseAfterToolResult(
                        output: "ERROR: Invalid arguments",
                        toolCall: toolCall, history: &history, serverContext: serverContext, serverCapabilities: capabilities
                    )
                    continue
                }

                // MARK: 并行只读预执行
                // 同一响应中从当前调用开始连续的只读调用并行执行，结果按原顺序逐条回填（UI 与模型看到的顺序不变）；
                // 写操作 / 需审批 / 特殊工具不参与并行，仍按顺序串行执行，审批顺序不变。
                if prefetchedResults[toolCall.id] == nil {
                    await prefetchParallelReadOnlyRun(startingWith: toolCall)
                }

                // MARK: 安全门评估：分级校验 + 权限映射 + 执行
                let gateResult: ToolGateResult
                if let prefetched = prefetchedResults.removeValue(forKey: toolCall.id) {
                    gateResult = prefetched
                } else {
                    gateResult = await ToolSafetyGate.evaluate(
                    toolCall: toolCall,
                    tool: tool,
                    arguments: arguments,
                    sshClient: sshClient,
                    permissionLevel: permissionLevel,
                    serverID: serverID,
                    policyStore: approvalPolicyStore,
                    previewBuilder: approvalPreviewBuilder,
                    onConfirmation: { [onToolCallNeedsConfirmation] request in
                        await onToolCallNeedsConfirmation?(request) ?? .denied
                    },
                    onOutput: { [onToolOutputUpdate] output in onToolOutputUpdate?(output) },
                    onAgentEvents: { [onAgentStreamEvents] events in onAgentStreamEvents?(events) }
                    )
                }

                switch gateResult {
                case .executed(let result, let hadWrite):
                    if hadWrite { hadWriteOperations = true }
                    let cmdMsg = Message(role: .command, content: toolCall.explanation, toolCall: toolCall, toolOutput: result.output, reasoningContent: roundReasoning)
                    newMessages.append(cmdMsg)
                    history.append(cmdMsg)
                    await onIntermediateMessage?(cmdMsg)

                    // Skill 激活成功时，插入 skillLoaded 系统消息（解析逻辑下沉到 SpecialToolHandler）
                    if let skillMsg = SpecialToolHandler.skillLoadedMessage(forToolName: toolCall.toolName, output: result.output) {
                        newMessages.append(skillMsg)
                        history.append(skillMsg)
                        await onIntermediateMessage?(skillMsg)
                    }

                    let modelOutput = result.output
                    response = try await nextResponseAfterToolResult(
                        output: modelOutput, toolCall: toolCall, history: &history, serverContext: serverContext, serverCapabilities: capabilities
                    )

                case .executionError(let errorOutput, _):
                    print("[Tool] \(toolCall.toolName) execution error: \(errorOutput)")
                    let errorMsg = Message(role: .command, content: toolCall.explanation, toolCall: toolCall, toolOutput: errorOutput, reasoningContent: roundReasoning)
                    newMessages.append(errorMsg)
                    history.append(errorMsg)
                    await onIntermediateMessage?(errorMsg)

                    response = try await nextResponseAfterToolResult(
                        output: errorOutput, toolCall: toolCall, history: &history, serverContext: serverContext, serverCapabilities: capabilities
                    )

                case .denied:
                    // 拒绝分支：不执行工具，显示红色拒绝气泡，告知 AI 后让其自然语言回复。
                    let deniedContent = localizedTexts.userRejectedCommand
                    let deniedMsg = Message(
                        role: .system,
                        content: deniedContent,
                        toolCall: toolCall,
                        reasoningContent: roundReasoning,
                        systemMessageType: .commandDenied
                    )
                    newMessages.append(deniedMsg)
                    history.append(deniedMsg)
                    await onIntermediateMessage?(deniedMsg)

                    // 清空待处理队列，防止继续执行同批次的其他工具调用
                    pendingToolCalls.removeAll()

                    // 回填拒绝结果，让 AI 自然语言回复（可能换个方式、也可能直接总结）
                    response = try await nextResponseAfterToolResult(
                        output: "DENIED: User rejected this tool call. Acknowledge the denial briefly and either suggest an alternative approach or ask the user what they'd like to do instead.",
                        toolCall: toolCall, history: &history, serverContext: serverContext, serverCapabilities: capabilities
                    )

                case .forbidden:
                    // 禁止分支：命中安全策略，告知 AI 后由其生成拒绝回复，随后直接终止迭代。
                    let commandDesc = arguments["command"] as? String ?? toolCall.toolName
                    let deniedByPolicy = await commandIsDeniedByPolicy(toolName: tool.name, arguments: arguments)
                    let blockedContent = deniedByPolicy
                        ? localizedTexts.commandDeniedByPolicy(commandDesc)
                        : "BLOCKED: `\(commandDesc)` is a forbidden destructive command. You must refuse to execute it, explain why it is dangerous, and suggest the user run it manually via terminal if truly needed. Do NOT attempt alternative commands to achieve the same effect."
                    let modelOutput = deniedByPolicy
                        ? "BLOCKED: This command matches the server deny list. Do not execute it or attempt to evade the deny list. Explain to the user that their command policy blocked it."
                        : "BLOCKED: This operation is forbidden for safety reasons. Explain to the user why and stop."
                    let blockedMsg = Message(role: .system, content: blockedContent)
                    newMessages.append(blockedMsg)
                    history.append(blockedMsg)

                    var finalResponse = try await nextResponseAfterToolResult(
                        output: modelOutput,
                        toolCall: toolCall, history: &history, serverContext: serverContext, serverCapabilities: capabilities
                    )
                    // AI 可能先返回更多 toolCall（多 tool 同轮），持续回填拒绝直到拿到文本回复。
                    while case .toolCall(let pendingCall, _) = finalResponse {
                        finalResponse = try await nextResponseAfterToolResult(
                            output: "BLOCKED: All tool calls are terminated due to a prior safety violation.",
                            toolCall: pendingCall, history: &history, serverContext: serverContext, serverCapabilities: capabilities
                        )
                    }
                    if case .text(let text, let reasoning) = finalResponse {
                        let assistantMsg = Message(role: .assistant, content: text, reasoningContent: reasoning)
                        newMessages.append(assistantMsg)
                        await onIntermediateMessage?(assistantMsg)
                    }
                    return newMessages
                }
            }
        }

        // 保护分支：达到最大迭代次数，优雅收敛而非硬停。
        switch response {
        case .text(let text, let reasoning):
            // 最后一轮 AI 已经给出了文本回复，直接返回即可。
            let assistantMsg = Message(role: .assistant, content: text, reasoningContent: reasoning)
            newMessages.append(assistantMsg)
            await onIntermediateMessage?(assistantMsg)

        case .toolCall(let toolCall, _):
            // AI 仍想调用工具，用 tool result 通知它收敛并给出总结。
            let limitOutput = "SYSTEM: Tool execution limit reached. Do NOT call any more tools. Please provide a comprehensive final answer based on all the information you have gathered so far."
            // 丢弃同一响应中尚未执行的工具调用，确保这里真的向模型发出收敛请求。
            pendingToolCalls.removeAll()
            let summaryResponse = try await nextResponseAfterToolResult(
                output: limitOutput,
                toolCall: toolCall,
                history: &history,
                serverContext: serverContext,
                serverCapabilities: capabilities
            )

            switch summaryResponse {
            case .text(let text, let reasoning):
                let assistantMsg = Message(role: .assistant, content: text, reasoningContent: reasoning)
                newMessages.append(assistantMsg)
                await onIntermediateMessage?(assistantMsg)
            case .toolCall:
                // AI 仍然尝试调用工具，硬停兜底
                let timeoutMsg = Message(role: .system, content: "已达到工具调用上限，请查看上方已收集的信息。")
                newMessages.append(timeoutMsg)
            }
        }
        return newMessages
    }

    // MARK: - Parallel Read-Only Calls

    /// 允许并行预执行的只读工具（仍需本次参数被工具判定为 `.safe`）。
    static let parallelSafeToolNames: Set<String> = [
        "read_file", "glob", "grep", "web_search", "web_fetch", "memory_read", "execute_ssh_command",
        "poll_background_command",
    ]
    /// 单批并行的最大调用数。
    static let maxParallelReadOnlyCalls = 4

    /// 拒绝列表命中时，聊天里用策略文案，而不是「破坏性禁止命令」那句。
    private func commandIsDeniedByPolicy(toolName: String, arguments: [String: Any]) async -> Bool {
        guard toolName == "execute_ssh_command",
              let serverID,
              let command = arguments["command"] as? String else { return false }
        let policy = await approvalPolicyStore.commandPolicy(for: serverID)
        return CommandHardening.policyDecision(command: command, policy: policy) == .denied
    }

    /// 是否可与相邻只读调用并行：只读工具 + 本次参数判定为 safe + 当前权限下无需确认 + 参数完整。
    func isParallelSafe(_ call: ToolCall) -> Bool {
        guard Self.parallelSafeToolNames.contains(call.toolName),
              !call.isTruncated,
              permissionLevel.effectiveSafetyLevel(.safe) == .safe,
              let tool = toolRegistry.tool(named: call.toolName),
              let arguments = try? preparedArguments(for: call) else { return false }
        return permissionLevel.effectiveSafetyLevel(tool.validateSafety(arguments: arguments)) == .safe
    }

    /// 解码参数并注入内部参数（与串行路径一致）。
    private func preparedArguments(for call: ToolCall) throws -> [String: Any] {
        var arguments = try call.decodedArguments()
        if let serverID {
            arguments["_serverID"] = serverID.uuidString
        }
        if !attachments.isEmpty {
            arguments["_attachments"] = attachments
        }
        return arguments
    }

    /// 从 `first` 开始取同一响应中连续的只读调用（≥2 条时）并行执行，结果存入 `prefetchedResults`。
    /// 第一条调用的实时输出照常推给 UI，其余静默执行。
    private func prefetchParallelReadOnlyRun(startingWith first: ToolCall) async {
        guard !pendingToolCalls.isEmpty, isParallelSafe(first) else { return }
        var run = [first]
        for call in pendingToolCalls {
            guard run.count < Self.maxParallelReadOnlyCalls, isParallelSafe(call) else { break }
            run.append(call)
        }
        guard run.count >= 2 else { return }

        let liveOutput: @MainActor @Sendable (String) -> Void = { @MainActor [onToolOutputUpdate] output in
            onToolOutputUpdate?(output)
        }
        let silentOutput: @MainActor @Sendable (String) -> Void = { @MainActor _ in }
        let results = await withTaskGroup(of: (String, ToolGateResult).self) { group in
            for (index, call) in run.enumerated() {
                let onOutput = index == 0 ? liveOutput : silentOutput
                group.addTask { [self] in
                    guard let tool = self.toolRegistry.tool(named: call.toolName),
                          let arguments = try? self.preparedArguments(for: call) else {
                        return (call.id, .executionError("ERROR: Invalid arguments", ToolOutcome(status: .failed)))
                    }
                    let result = await ToolSafetyGate.evaluate(
                        toolCall: call,
                        tool: tool,
                        arguments: arguments,
                        sshClient: self.sshClient,
                        permissionLevel: self.permissionLevel,
                        serverID: self.serverID,
                        policyStore: self.approvalPolicyStore,
                        previewBuilder: self.approvalPreviewBuilder,
                        // 只读调用不会请求确认；保险起见按拒绝处理
                        onConfirmation: { _ in .denied },
                        onOutput: onOutput,
                        onAgentEvents: { _ in }
                    )
                    return (call.id, result)
                }
            }
            var collected: [String: ToolGateResult] = [:]
            for await (id, result) in group {
                collected[id] = result
            }
            return collected
        }
        prefetchedResults.merge(results) { _, new in new }
    }

    /// 截断工具调用回填给模型的结果（英文，模型可见）。
    static let truncatedToolCallOutput = "ERROR: This tool call was cut off because the response reached the max output token limit before its arguments were complete, so nothing was executed. Retry with a smaller call: split large file content into several smaller write/edit calls, or shorten the command."

    // MARK: - Streaming Helper

    /// 消费 `StreamingDelta` 流并聚合为单次 `AIResponse`。
    /// - Parameter streamFactory: 创建流式响应的工厂闭包。
    /// - Returns: 聚合后的文本响应或工具调用响应。
    /// - Throws: 当流中收到 `.error` 事件时抛出对应错误。
    /// - Side Effects: 逐段触发 `onReasoningUpdate` / `onContentUpdate` 回调。
    /// 待处理的剩余 tool call 队列（当模型一次返回多个 tool_calls 时使用）。
    private var pendingToolCalls: [ToolCall] = []
    /// 并行预执行的只读调用结果（按 call id），按原顺序逐条消费。
    private var prefetchedResults: [String: ToolGateResult] = [:]

    /// 工具执行结果回填后决定下一步：若队列中还有待处理的 tool call 则直接返回，否则请求 AI。
    /// 请求 AI 前做循环内压缩重估（修改调用方的 history）。
    /// - Parameters:
    ///   - output: 刚执行完的工具输出文本。
    ///   - toolCall: 对应的工具调用信息。
    ///   - history: 当前完整会话历史（inout：压缩会原地裁剪）。
    ///   - serverContext: 服务器上下文。
    /// - Returns: 下一个 tool call（队列非空时）或 AI 的新响应。
    private func nextResponseAfterToolResult(
        output: String,
        toolCall: ToolCall,
        history: inout [Message],
        serverContext: String,
        serverCapabilities: ServerCapabilities
    ) async throws -> AIResponse {
        try Task.checkCancellation()

        // UserAIService 从 conversationHistory 构造协议消息。部分分支只产生 system UI
        // 消息（拒绝、未知工具、参数错误、迭代上限），因此在这里补齐模型可见的 tool result。
        // 已执行工具通常已由调用方追加 command；按 call id + output 去重即可。
        if !history.contains(where: {
            $0.role == .command
                && $0.toolCall?.id == toolCall.id
                && $0.toolOutput == output
        }) {
            history.append(Message(
                role: .command,
                content: toolCall.explanation,
                toolCall: toolCall,
                toolOutput: output
            ))
        }

        if !pendingToolCalls.isEmpty {
            return .toolCall(pendingToolCalls.removeFirst(), reasoning: nil)
        }
        // 循环内压缩：每轮请求 AI 前重估 token，剩余预算不足时裁剪 history
        await compactInLoopIfNeeded(
            &history,
            serverContext: serverContext,
            serverCapabilities: serverCapabilities
        )
        // inout 参数不能被 escaping 闭包捕获，先取值快照
        let snapshot = history
        return try await sendWithStreaming { [snapshot] in
            self.aiService.sendToolResultStreaming(
                output, forToolCall: toolCall, conversationHistory: snapshot, serverContext: serverContext, serverID: self.serverID, permissionLevel: self.permissionLevel, serverName: self.serverName, serverCapabilities: serverCapabilities
            )
        }
    }

    /// 循环内按需压缩：轻量估算（不查记忆）+ 复用 ContextCompactor 裁剪。
    /// 仅剩余预算 < compactionReserve(20k) 时触发；依赖问题 1 的 .aiContext 摘要类型，
    /// 否则压缩产物会被 MessageBuilder 重写丢失。
    private func compactInLoopIfNeeded(
        _ history: inout [Message],
        serverContext: String,
        serverCapabilities: ServerCapabilities
    ) async {
        guard let builder = contextBuilder, let compactor = contextCompactor, let serverID else { return }
        let fixedTokens = aiService.estimateRequestOverheadTokens(
            serverContext: serverContext,
            permissionLevel: permissionLevel,
            serverName: serverName,
            serverCapabilities: serverCapabilities
        )
        let (estimated, needed) = builder.estimateCompactionNeed(
            fixedTokens: fixedTokens,
            messages: history,
            maxContextTokens: maxContextTokens
        )
        guard needed else { return }
        await onContextCompressing?(true)
        if let result = await compactor.compactIfNeeded(
            serverID: serverID,
            messages: history,
            maxContextTokens: maxContextTokens,
            currentTokens: estimated
        ) {
            history = result.compactedMessages
        }
        await onContextCompressing?(false)
    }

    private func sendWithStreaming(_ streamFactory: @escaping @Sendable () -> AsyncStream<StreamingDelta>) async throws -> AIResponse {
        try Task.checkCancellation()
        let stream = streamFactory()

        let result = try await AIResponseConsumer.consume(
            stream: stream,
            onReasoning: { [onReasoningUpdate] text in onReasoningUpdate?(text) },
            onContent: { [onContentUpdate] text in onContentUpdate?(text) },
            onContextCompressing: { [onContextCompressing] flag in onContextCompressing?(flag) },
            suppressCallbacks: false
        )

        pendingToolCalls = result.pendingToolCalls
        return result.response
    }

}
