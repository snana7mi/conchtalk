/// 文件说明：ExecuteNaturalLanguageCommandUseCase，负责编排自然语言指令在 AI 与工具之间的多轮执行闭环。
import Foundation

/// ExecuteNaturalLanguageCommandUseCase：
/// 将自然语言请求转为可执行步骤，按「AI 回复 -> 工具调用 -> 回填结果」循环推进，
/// 直到得到最终答案或达到安全迭代上限。
///
/// 循环遵守几条规则：
/// - 模型发起的每个调用都得到一条结果，没有执行的也要说明原因，模型才知道实际发生了什么。
/// - 一次运行里已经发过的内容不再改动，只在末尾追加；空间不够时才压缩（见 `makeRoom`）。
/// - 用户拒绝、命中禁止规则、原地打转、达到上限，都会让模型用文字收尾，而不是直接停下。
nonisolated final class ExecuteNaturalLanguageCommandUseCase: @unchecked Sendable {
    /// LocalizedTexts：
    /// 循环自己写进聊天的几句话。给模型看的文本一律用英文，不在这里。
    struct LocalizedTexts: Sendable {
        var userRejectedCommand = String(localized: "You declined this step, so it was not run.", bundle: LanguageSettings.currentBundle)
        var approvalExpired = String(localized: "Nobody approved this step in time, so it was not run.", bundle: LanguageSettings.currentBundle)
        var commandDeniedByPolicy: @Sendable (String) -> String = { command in
            String(localized: "Blocked: \(command) matches this server's deny list and was not run.", bundle: LanguageSettings.currentBundle)
        }
        var commandForbidden: @Sendable (String) -> String = { command in
            String(localized: "Blocked: \(command) could destroy this server, so ConchTalk never runs it.", bundle: LanguageSettings.currentBundle)
        }
        var stoppedWithoutAnswer = String(localized: "Stopped before reaching a final answer. The steps above show what was done. Send “continue” to pick it up from here.", bundle: LanguageSettings.currentBundle)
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
    /// 模型最多连续要求执行几次工具（默认 50；子 agent 注入更小值以更快收敛）。
    private let maxIterations: Int

    /// 授权策略协作者：确认前查询自动放行、提供最窄建议规则、持久化/会话信任。
    /// - Note: 默认 `NoOpApprovalPolicy`（永远弹窗、不记忆），生产环境注入真实 `ApprovalPolicyStore`。
    let approvalPolicyStore: ApprovalPolicyProviding
    /// 写操作预览协作者：确认前构建 Diff/影响预览。
    let approvalPreviewBuilder: ApprovalPreviewProviding

    /// 上下文压缩器（可选）：空间不够时，把较早的对话压成交接说明。
    var contextCompactor: ContextCompactor?
    /// 模型上下文窗口可用的 token 数。
    var maxContextTokens: Int = 100_000

    /// 工具调用需要用户确认时触发（通常用于危险操作二次确认）。
    /// - Note: 未设置时默认按拒绝处理。
    var onToolCallNeedsConfirmation: (@Sendable (ConfirmationRequest) async -> CommandApproval)?
    /// AI 通过 `suggest_agent_connection` 工具建议连接编码代理时触发。
    /// - Parameter preferredAgent: AI 建议的代理类型（可为 nil）。
    /// - Returns: 用户的选择结果。
    var onAgentConnectionSuggested: (@Sendable (_ preferredAgent: String?, _ cwd: String?) async -> AgentConnectionResult)?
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
    /// 工具调用排上队、开始、等待批准、有新输出或被跳过时回调。
    var onToolStep: (@MainActor @Sendable (ToolStepEvent) -> Void)?
    /// ACP 编码代理流式事件批量回调（已在后台完成 JSON 解码）。
    /// 与 150ms 文本节流窗口对齐，每个窗口内解析出的事件一次性推送。
    var onAgentStreamEvents: (@MainActor @Sendable ([AgentStreamEvent]) -> Void)?
    /// 上下文压缩状态变化回调。`true` = 压缩开始，`false` = 压缩结束。
    var onContextCompressing: (@MainActor @Sendable (Bool) -> Void)?
    /// 与 AI 服务的连接出了问题、正在重试时传 `true`，恢复后传 `false`。
    var onRetrying: (@MainActor @Sendable (Bool) -> Void)?

    /// 服务器名称，用于 AI 身份标识。
    var serverName: String = "AI Assistant"

    /// 用户附带的文件附件，在工具执行时注入到参数中。
    var attachments: [FileAttachment] = []

    /// 本次执行过程中是否有 `.needsConfirmation` 级别的工具调用被批准并执行。
    /// 由 TaskExecutionCoordinator 读取，用于判断是否需要刷新系统环境探测结果。
    /// 安全性：写入发生在 execute() 内部，读取发生在 execute() 返回后，天然顺序访问。
    private(set) var hadWriteOperations = false
    /// 本次执行到目前为止产生的消息。中途出错或被取消时，调用方从这里取已经完成的部分。
    private(set) var recordedMessages: [Message] = []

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
        localizedTexts: LocalizedTexts = LocalizedTexts(),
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

    // MARK: - 主流程

    /// Run：一次运行中的状态。
    private struct Run {
        /// 发给模型的对话。
        var history: [Message]
        /// 用户这次的要求。第一次请求由 AIService 附在最后，得到回复后才加进 `history`。
        var request: Message?
        var budget: ContextBudget
        let serverContext: String
        let capabilities: ServerCapabilities
        var repeats = RepeatedCallDetector()
        /// 交接说明写失败过，除非空间真的用完，否则不再尝试。
        var summaryFailed = false
        /// 最近一条工具结果，请求模型时一起交出。
        var lastResult: (call: ToolCall, output: String)?

        /// 还剩多少空间。
        var remaining: Int { budget.remaining(after: outgoing) }
        private var outgoing: [Message] { history + (request.map { [$0] } ?? []) }

        /// 模型的窗口装不下现在的内容：估算偏小，或者设置里的窗口比实际的大。按现在的用量收紧。
        mutating func tightenBudget() {
            budget = ContextBudget(maxTokens: min(budget.maxTokens, budget.used(by: outgoing)), fixedTokens: budget.fixedTokens)
        }
    }

    /// 处理完一个调用之后做什么。
    private enum NextMove {
        /// 继续处理同一回复里的下一个调用。
        case nextCall
        /// 同一回复里剩下的调用不再执行，把结果交给模型。
        case askModel(skipping: String)
        /// 不再执行任何工具，让模型用文字收尾。
        case wrapUp(skipping: String)
        /// 直接结束这次运行。
        case end
    }

    /// 执行自然语言指令主流程。
    /// - Parameters:
    ///   - userMessage: 用户最新输入。
    ///   - conversationHistory: 进入本轮前的历史消息。
    ///   - serverContext: 服务器上下文（主机、账号、系统等）。
    /// - Returns: 本轮新增消息（assistant/command/system），用于追加到会话。
    /// - Throws: 当 AI 流式请求失败、流中返回错误事件，或任务被取消时抛出。
    /// - Side Effects:
    ///   - 可能触发用户审批回调、流式文本回调和中间消息回调。
    ///   - 可能通过工具执行远端命令并产生外部系统副作用。
    /// - Error Handling: 工具不存在、参数错误、执行失败、用户拒绝、安全禁止都不会抛出，而是作为结果交给模型。
    func execute(userMessage: String, conversationHistory: [Message], serverContext: String) async throws -> [Message] {
        recordedMessages = []
        hadWriteOperations = false

        let capabilities = await sshClient.serverCapabilities
        var run = Run(
            history: ToolResultContextPolicy.settled(
                Self.currentContext(in: conversationHistory).filter { !$0.isDirectAgentStep }
            ),
            request: Message(role: .user, content: userMessage),
            budget: ContextBudget(
                maxTokens: maxContextTokens,
                fixedTokens: aiService.estimateRequestOverheadTokens(
                    serverContext: serverContext,
                    permissionLevel: permissionLevel,
                    serverName: serverName,
                    serverCapabilities: capabilities
                )
            ),
            serverContext: serverContext,
            capabilities: capabilities
        )

        var reply = try await requestReply(&run)
        // 之后的请求只带 history，不补上的话，模型执行完第一个工具就看不到用户问的是什么。
        if let request = run.request { run.history.append(request) }
        run.request = nil

        for _ in 0..<maxIterations {
            guard !reply.toolCalls.isEmpty else { return await finish(with: reply, &run) }
            switch try await perform(reply, &run) {
            case .nextCall, .askModel: reply = try await requestReply(&run)
            case .wrapUp: return try await wrapUp(&run)
            case .end: return recordedMessages
            }
        }

        guard !reply.toolCalls.isEmpty else { return await finish(with: reply, &run) }
        await recordText(of: reply, &run)
        await skip(reply.toolCalls[...], because: Self.limitReached, &run)
        return try await wrapUp(&run)
    }

    /// 聊天记录里模型还看得到的部分：用户上次清理上下文之后的消息；之后又压缩过的，从交接说明开始。
    static func currentContext(in messages: [Message]) -> [Message] {
        guard let start = messages.lastIndex(where: { $0.systemMessageType == .contextBreak || $0.isHandoffNote }) else { return messages }
        return Array(messages[(messages[start].isHandoffNote ? start : start + 1)...])
    }

    /// 按顺序处理模型一次回复里的全部调用。
    private func perform(_ reply: AIReply, _ run: inout Run) async throws -> NextMove {
        await onToolStep?(.planned(reply.toolCalls))
        await recordText(of: reply, &run)
        // 先说了话时，推理跟着那条消息；否则跟着第一个调用
        var reasoning = reply.text.isEmpty ? reply.reasoning : nil
        var prefetched: [Int: Evaluation] = [:]
        var move = NextMove.nextCall

        for (index, call) in reply.toolCalls.enumerated() {
            if prefetched[index] == nil {
                prefetched.merge(await runReadOnlyBatch(in: reply.toolCalls, from: index)) { _, new in new }
            }
            do {
                move = try await handle(call, reasoning: reasoning, prefetched: prefetched[index], &run)
            } catch {
                // 和它一起执行的几个也要留下记录
                for later in prefetched.keys.sorted() where later > index {
                    if let evaluation = prefetched[later] { await recordStopped(reply.toolCalls[later], evaluation, reasoning: nil, &run) }
                }
                throw error
            }
            reasoning = nil
            switch move {
            case .nextCall:
                continue
            case .askModel(let reason), .wrapUp(let reason):
                await skip(reply.toolCalls[(index + 1)...], because: reason, &run)
                return move
            case .end:
                return .end
            }
        }
        return move
    }

    /// 不再执行工具，让模型用文字收尾。模型坚持要调用工具时最多再问一次。
    private func wrapUp(_ run: inout Run) async throws -> [Message] {
        for _ in 0..<2 {
            let reply = try await requestReply(&run)
            guard !reply.toolCalls.isEmpty else { return await finish(with: reply, &run) }
            await skip(reply.toolCalls[...], because: Self.noMoreTools, &run)
        }
        await record(Message(role: .system, content: localizedTexts.stoppedWithoutAnswer, systemMessageType: .error), &run)
        return recordedMessages
    }

    private func finish(with reply: AIReply, _ run: inout Run) async -> [Message] {
        await recordText(of: reply, &run)
        return recordedMessages
    }

    // MARK: - 处理一个调用

    private func handle(
        _ call: ToolCall,
        reasoning: String?,
        prefetched: Evaluation?,
        _ run: inout Run
    ) async throws -> NextMove {
        // 已经执行过的，停止时也要先记录
        if prefetched == nil { try Task.checkCancellation() }

        func fail(_ output: String) async -> NextMove {
            await record(call, ToolOutcome(status: .failed), output: output, reasoning: reasoning, &run)
            return .nextCall
        }

        // 参数没传完，不能执行，也不应询问审批
        if call.isTruncated { return await fail(Self.truncatedToolCallOutput) }

        switch call.toolName {
        case "suggest_agent_connection":
            return await suggestAgentConnection(call, reasoning: reasoning, &run)
        case DispatchSubagentTool.toolName:
            return try await dispatchSubagents(call, reasoning: reasoning, &run)
        default:
            break
        }

        guard let tool = toolRegistry.tool(named: call.toolName) else {
            let available = toolRegistry.tools.filter(\.isAvailable).map(\.name).sorted().joined(separator: ", ")
            return await fail("ERROR: Unknown tool '\(call.toolName)'. Available tools: \(available)")
        }
        let arguments: [String: Any]
        do {
            arguments = try preparedArguments(for: call)
        } catch {
            return await fail("ERROR: The arguments are not a valid JSON object, so nothing was run.")
        }

        switch call.toolName {
        case UpdatePlanTool.toolName:
            // 纯展示工具，没有远端副作用，不走审批
            switch AgentPlanUpdate.parse(arguments) {
            case .success(let update):
                await record(call, ToolOutcome(status: .succeeded), output: update.modelAcknowledgement, reasoning: reasoning, &run)
                return .nextCall
            case .failure(let error):
                return await fail("ERROR: \(error.message)")
            }
        case AskUserTool.toolName:
            // 问题卡片显示后结束本轮，用户的回答作为下一条消息；排在后面的调用要等这个回答，不再执行
            guard let question = UserQuestion.parse(arguments) else {
                return await fail("ERROR: 'question' must be a non-empty string.")
            }
            await record(call, ToolOutcome(status: .succeeded), title: question.question, output: question.modelAcknowledgement, reasoning: reasoning, &run)
            return .end
        default:
            return try await runTool(tool, call, arguments: arguments, reasoning: reasoning, prefetched: prefetched, &run)
        }
    }

    /// 经过安全门执行一个普通工具。
    private func runTool(
        _ tool: ToolProtocol,
        _ call: ToolCall,
        arguments: [String: Any],
        reasoning: String?,
        prefetched: Evaluation?,
        _ run: inout Run
    ) async throws -> NextMove {
        let evaluation = if let prefetched {
            prefetched
        } else {
            await evaluate(tool, call, arguments: arguments)
        }
        if Task.isCancelled { await recordStopped(call, evaluation, reasoning: reasoning, &run) }
        try Task.checkCancellation()

        switch evaluation.result {
        case .executed(let execution, let hadWrite):
            if hadWrite { hadWriteOperations = true }
            let outcome = execution.outcome ?? ToolOutcome(status: execution.isSuccess ? .succeeded : .failed)
            let move = await recordRun(call, outcome, output: execution.output, changedState: hadWrite, reasoning: reasoning, &run)
            if let notice = SpecialToolHandler.skillLoadedMessage(forToolName: call.toolName, output: execution.output) {
                await record(notice, &run)
            }
            return move
        case .executionError(let output, let outcome):
            return await recordRun(call, outcome, output: output, changedState: false, reasoning: reasoning, &run)
        case .denied:
            return await recordDenial(of: call, reasoning: reasoning, &run)
        case .unanswered:
            return await recordUnanswered(call, reasoning: reasoning, &run)
        case .forbidden:
            let command = arguments["command"] as? String ?? call.toolName
            let byPolicy = await commandIsDeniedByPolicy(toolName: tool.name, arguments: arguments)
            await record(
                call,
                ToolOutcome(status: .blocked),
                title: byPolicy ? localizedTexts.commandDeniedByPolicy(command) : localizedTexts.commandForbidden(command),
                output: byPolicy ? Self.blockedByDenyList : Self.blockedAsDestructive,
                reasoning: reasoning,
                &run
            )
            return .wrapUp(skipping: Self.noMoreTools)
        }
    }

    private func evaluate(
        _ tool: ToolProtocol,
        _ call: ToolCall,
        arguments: [String: Any]
    ) async -> Evaluation {
        let liveOutput = LiveOutput()
        let result = await ToolSafetyGate.evaluate(
            toolCall: call,
            tool: tool,
            arguments: arguments,
            sshClient: sshClient,
            permissionLevel: permissionLevel,
            serverID: serverID,
            policyStore: approvalPolicyStore,
            previewBuilder: approvalPreviewBuilder,
            onConfirmation: { [self] request in await approval(for: request) },
            onStart: { [onToolStep] in onToolStep?(.running(call)) },
            onOutput: { [onToolStep] output in
                liveOutput.text = output
                onToolStep?(.output(callID: call.id, text: output))
            },
            onAgentEvents: { [onAgentStreamEvents] events in onAgentStreamEvents?(events) }
        )
        let wasStopped = Task.isCancelled
        await liveOutput.settle()
        return Evaluation(result: result, liveOutput: liveOutput.text, wasStopped: wasStopped)
    }

    /// 用户停止了任务：记下已经开始的调用执行到哪，下一轮模型才知道这一步可能只做了一半。
    private func recordStopped(_ call: ToolCall, _ evaluation: Evaluation, reasoning: String?, _ run: inout Run) async {
        let result = evaluation.result
        guard !result.neverRan else { return }
        // 停止之前就已经执行完的，结果是完整的
        let outcome = evaluation.wasStopped ? nil : result.outcome
        await record(
            call,
            outcome ?? ToolOutcome(status: .cancelled, duration: result.outcome?.duration),
            output: result.output ?? evaluation.liveOutput,
            reasoning: reasoning,
            &run
        )
    }

    private func approval(for request: ConfirmationRequest) async -> CommandApproval {
        await onToolStep?(.awaitingApproval(request.toolCall))
        return await onToolCallNeedsConfirmation?(request) ?? .denied
    }

    // MARK: - 特殊工具

    private func suggestAgentConnection(_ call: ToolCall, reasoning: String?, _ run: inout Run) async -> NextMove {
        let answer = await SpecialToolHandler.handleSuggestAgentConnection(toolCall: call) { [onAgentConnectionSuggested] agent, cwd in
            await onAgentConnectionSuggested?(agent, cwd) ?? .cancelled
        }
        await record(call, ToolOutcome(status: .succeeded), output: answer.output, reasoning: reasoning, &run)
        return answer.endsRun ? .end : .nextCall
    }

    private func dispatchSubagents(_ call: ToolCall, reasoning: String?, _ run: inout Run) async throws -> NextMove {
        // 严格模式下只读工具也要确认；这个工具不经过安全门，在这里应用同样的规则
        if permissionLevel.effectiveSafetyLevel(.safe) == .needsConfirmation {
            let request = ConfirmationRequest(toolCall: call, preview: nil, suggestedRule: nil, canRemember: false)
            switch await approval(for: request) {
            case .denied: return await recordDenial(of: call, reasoning: reasoning, &run)
            case .expired: return await recordUnanswered(call, reasoning: reasoning, &run)
            case .approvedOnce, .approvedForSession, .approvedAlways: break
            }
        }
        guard let subagentRunner else {
            await record(call, ToolOutcome(status: .failed), output: "ERROR: Subagents are not available here. Do this work yourself.", reasoning: reasoning, &run)
            return .nextCall
        }

        await onToolStep?(.running(call))
        let start = ContinuousClock.now
        let dispatch = await SubagentDispatchHandler.handle(toolCall: call, runner: subagentRunner)
        let status: ToolOutcome.Status = Task.isCancelled ? .cancelled : dispatch.succeeded ? .succeeded : .failed
        let outcome = ToolOutcome(status: status, duration: start.duration(to: .now).seconds)
        await record(call, outcome, output: dispatch.output, reasoning: reasoning, &run)
        try Task.checkCancellation()
        return .nextCall
    }

    // MARK: - 并行只读调用

    /// 允许并行执行的只读工具（仍需本次参数被工具判定为 `.safe`）。
    static let parallelSafeToolNames: Set<String> = [
        "read_file", "find_files", "grep_files", "web_search", "web_fetch", "execute_ssh_command",
        PollBackgroundCommandTool.toolName,
    ]
    /// 单批并行的最大调用数。
    static let maxParallelReadOnlyCalls = 4

    /// 是否可与相邻只读调用并行：只读工具 + 本次参数判定为 safe + 当前权限下无需确认 + 参数完整。
    func isParallelSafe(_ call: ToolCall) -> Bool {
        guard Self.parallelSafeToolNames.contains(call.toolName),
              !call.isTruncated,
              permissionLevel.effectiveSafetyLevel(.safe) == .safe,
              let tool = toolRegistry.tool(named: call.toolName),
              let arguments = try? preparedArguments(for: call) else { return false }
        return permissionLevel.effectiveSafetyLevel(tool.validateSafety(arguments: arguments)) == .safe
    }

    /// 从 `start` 开始有两个以上连续的只读调用时并行执行，返回各自的结果。
    /// 写操作、需审批和特殊工具不参与，仍按顺序执行；结果也按原来的顺序记录。
    private func runReadOnlyBatch(in calls: [ToolCall], from start: Int) async -> [Int: Evaluation] {
        let batch = calls.indices[start...].prefix(Self.maxParallelReadOnlyCalls).prefix { isParallelSafe(calls[$0]) }
        guard batch.count > 1 else { return [:] }
        return await withTaskGroup(of: (Int, Evaluation).self) { group in
            for index in batch {
                group.addTask { [self] in
                    let call = calls[index]
                    guard let tool = toolRegistry.tool(named: call.toolName),
                          let arguments = try? preparedArguments(for: call) else {
                        let failure = ToolGateResult.executionError("ERROR: Invalid arguments", ToolOutcome(status: .failed))
                        return (index, Evaluation(result: failure, liveOutput: "", wasStopped: false))
                    }
                    return (index, await evaluate(tool, call, arguments: arguments))
                }
            }
            return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
    }

    /// 解码参数，并注入以 `_` 开头的内部参数。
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

    /// 拒绝列表命中时，聊天里用策略文案，而不是「破坏性禁止命令」那句。
    private func commandIsDeniedByPolicy(toolName: String, arguments: [String: Any]) async -> Bool {
        guard toolName == "execute_ssh_command",
              let serverID,
              let command = arguments["command"] as? String else { return false }
        let policy = await approvalPolicyStore.commandPolicy(for: serverID)
        return CommandHardening.policyDecision(command: command, policy: policy) == .denied
    }

    // MARK: - 记录

    /// 加入历史，并交给界面显示、保存。
    private func record(_ message: Message, _ run: inout Run) async {
        run.history.append(message)
        recordedMessages.append(message)
        await onIntermediateMessage?(message)
    }

    private func recordText(of reply: AIReply, _ run: inout Run) async {
        guard !reply.text.isEmpty else { return }
        await record(Message(role: .assistant, content: reply.text, reasoningContent: reply.reasoning), &run)
    }

    /// 记下一个调用的结果。用户拒绝和被禁止的调用用系统消息，聊天里显示 `title`；其余显示调用自己的说明。
    private func record(
        _ call: ToolCall,
        _ outcome: ToolOutcome,
        title: String? = nil,
        output: String,
        reasoning: String?,
        _ run: inout Run
    ) async {
        let wasRefused = outcome.status == .denied || outcome.status == .blocked
        run.lastResult = (call, output)
        await record(Message(
            role: wasRefused ? .system : .command,
            content: title ?? call.explanation,
            toolCall: call.finished(outcome),
            toolOutput: output,
            reasoningContent: reasoning,
            systemMessageType: wasRefused ? .commandDenied : nil
        ), &run)
    }

    /// 记下一次实际执行，并检查是不是在原地打转。
    private func recordRun(
        _ call: ToolCall,
        _ outcome: ToolOutcome,
        output: String,
        changedState: Bool,
        reasoning: String?,
        _ run: inout Run
    ) async -> NextMove {
        await record(call, outcome, output: output, reasoning: reasoning, &run)
        let repeats = run.repeats.record(call, output: output, changedState: changedState)
        guard repeats >= RepeatedCallDetector.noticeCount, let last = run.history.indices.last else { return .nextCall }
        // 提醒只给模型看，聊天里仍是原来的输出
        run.history[last].resultForModel = ToolResultText.text(for: run.history[last]) + "\n" + RepeatedCallDetector.notice(count: repeats)
        return repeats >= RepeatedCallDetector.stopCount ? .wrapUp(skipping: Self.noMoreTools) : .nextCall
    }

    private func recordDenial(of call: ToolCall, reasoning: String?, _ run: inout Run) async -> NextMove {
        await record(
            call, ToolOutcome(status: .denied),
            title: localizedTexts.userRejectedCommand, output: ToolResultText.denied, reasoning: reasoning, &run
        )
        return .askModel(skipping: "NOT RUN: The user denied an earlier call in the same reply.")
    }

    /// 等审批等到超时：用户多半不在，再要求别的操作也没人批准。
    private func recordUnanswered(_ call: ToolCall, reasoning: String?, _ run: inout Run) async -> NextMove {
        await record(
            call, ToolOutcome(status: .denied),
            title: localizedTexts.approvalExpired, output: ToolResultText.unanswered, reasoning: reasoning, &run
        )
        return .wrapUp(skipping: Self.noMoreTools)
    }

    /// 没有轮到的调用也要给模型一个交代。不显示也不保存。
    private func skip(_ calls: ArraySlice<ToolCall>, because reason: String, _ run: inout Run) async {
        for call in calls {
            await onToolStep?(.skipped(callID: call.id))
            run.lastResult = (call, reason)
            run.history.append(Message(
                role: .command,
                content: call.explanation,
                toolCall: call.finished(ToolOutcome(status: .notRun)),
                toolOutput: reason
            ))
        }
    }

    // MARK: - 给模型的说明

    static let truncatedToolCallOutput = "ERROR: This tool call was cut off because the response reached the max output token limit before its arguments were complete, so nothing was executed. Retry with a smaller call: split large file content into several smaller write/edit calls, or shorten the command."
    private static let limitReached = "NOT RUN: Tool execution limit reached. No more tools can run in this turn. Answer now with what was done, what you found, and what is left to do."
    private static let noMoreTools = "NOT RUN: No more tools can run in this turn. Answer now with what was done, what you found, and what is left to do."
    private static let blockedByDenyList = "BLOCKED: This command matches the server's deny list and was not run. Do not try to reach the same effect another way. Tell the user their command policy blocked it."
    private static let blockedAsDestructive = "BLOCKED: This command could destroy the server and is never run by this app. Do not try to reach the same effect another way. Explain the danger; if it is truly needed, the user can run it in a terminal."

    // MARK: - 请求模型

    /// 请求模型的下一次回复。
    private func requestReply(_ run: inout Run) async throws -> AIReply {
        await makeRoom(&run)
        var rejections = 0
        while true {
            do {
                return try await stream(run)
            } catch let error as AIServiceError where error.isContextOverflow {
                run.tightenBudget()
                rejections += 1
                let madeRoom = switch rejections {
                case 1: await makeRoom(&run, mustShrink: true)
                // 腾过一次还是不够，说明模型的窗口比设置小得多，只能删掉较早的对话
                case 2: await compact(&run, mustShrink: true, writesNote: false)
                default: false
                }
                guard madeRoom || shortenNewestOutputs(&run) else { throw error }
            }
        }
    }

    /// 同一次回复里的几份输出拆不开，加起来可能就超过了小窗口。别的办法都不行时，最近的输出也缩短。
    /// - Returns: 历史是否变短了。
    private func shortenNewestOutputs(_ run: inout Run) -> Bool {
        var changed = false
        while run.remaining < run.budget.reserve, let halved = ToolResultContextPolicy.halvingLongestOutputs(in: run.history) {
            run.history = halved
            changed = true
        }
        return changed
    }

    private func stream(_ run: Run) async throws -> AIReply {
        try Task.checkCancellation()
        let deltas: AsyncStream<StreamingDelta>
        if let request = run.request {
            deltas = aiService.sendMessageStreaming(
                request.content, conversationHistory: run.history, serverContext: run.serverContext, serverID: serverID,
                permissionLevel: permissionLevel, serverName: serverName, serverCapabilities: run.capabilities
            )
        } else if let last = run.lastResult {
            deltas = aiService.sendToolResultStreaming(
                last.output, forToolCall: last.call, conversationHistory: run.history, serverContext: run.serverContext, serverID: serverID,
                permissionLevel: permissionLevel, serverName: serverName, serverCapabilities: run.capabilities
            )
        } else {
            throw AIServiceError.invalidResponse
        }
        return try await AIResponseConsumer.consume(
            stream: deltas,
            onReasoning: { [onReasoningUpdate] text in onReasoningUpdate?(text) },
            onContent: { [onContentUpdate] text in onContentUpdate?(text) },
            onRetrying: { [onRetrying] active in onRetrying?(active) }
        )
    }

    /// 空间不够时把较早的对话压成交接说明，还用得上的数值会记在里面。
    /// 写不成时才直接缩短较早的大段输出：模型看不到缺了什么，有的会重新去查，有的会编一个。
    /// 缩短以后还是不够，最后才删掉较早的对话。
    /// - Parameter mustShrink: 模型已经因为内容太长拒绝了请求。
    /// - Returns: 历史是否变短了。
    @discardableResult
    private func makeRoom(_ run: inout Run, mustShrink: Bool = false) async -> Bool {
        let reserve = run.budget.reserve
        guard mustShrink || run.remaining < reserve else { return false }
        let triesNote = !run.summaryFailed
        if triesNote {
            if await compact(&run, mustShrink: false) { return true }
            run.summaryFailed = true
        }

        let shortened = ToolResultContextPolicy.clearingOldOutputs(in: run.history)
        run.history = shortened ?? run.history
        // 已经被拒绝过一次时不知道超了多少，要多腾一些
        guard run.remaining < (mustShrink ? reserve : reserve / 2) else { return shortened != nil }
        return await compact(&run, mustShrink: true, writesNote: !triesNote) || shortened != nil
    }

    private func compact(_ run: inout Run, mustShrink: Bool, writesNote: Bool = true) async -> Bool {
        guard let contextCompactor, let serverID else { return false }
        await onContextCompressing?(true)
        let compacted = await contextCompactor.compact(
            serverID: serverID, messages: run.history, includesRequest: run.request == nil,
            budget: run.budget, mustShrink: mustShrink, writesNote: writesNote
        )
        await onContextCompressing?(false)
        guard let compacted else { return false }
        run.history = compacted
        // 交接说明随聊天记录保存（聊天里不显示），用户的下一条消息从它接着，不用再压缩一遍
        if let note = compacted.first(where: \.isHandoffNote), !recordedMessages.contains(where: { $0.id == note.id }) {
            recordedMessages.append(note)
        }
        return true
    }
}

/// Evaluation：一个调用执行完或被停止时的情况。
private nonisolated struct Evaluation: Sendable {
    let result: ToolGateResult
    /// 执行途中最近一次的输出。用户停止时，这是唯一能留下的结果。
    let liveOutput: String
    /// 还在执行时用户就停止了，结果可能不完整。
    let wasStopped: Bool
}

/// LiveOutput：收集执行途中最近一次的输出。
private nonisolated final class LiveOutput: @unchecked Sendable {
    /// 只在主线程上写；`settle()` 之后才读。
    var text = ""

    /// 等已经排到主线程上的写入完成。
    @MainActor func settle() {}
}

private nonisolated extension ToolGateResult {
    var outcome: ToolOutcome? {
        switch self {
        case .executed(let result, _): result.outcome
        case .executionError(_, let outcome): outcome
        case .denied, .unanswered, .forbidden: nil
        }
    }

    /// 正常返回的输出。出错时返回 nil。
    var output: String? {
        if case .executed(let result, _) = self { result.output } else { nil }
    }

    /// 没有获得批准，根本没有开始执行。
    var neverRan: Bool {
        switch self {
        case .denied, .unanswered, .forbidden: true
        case .executed, .executionError: false
        }
    }
}
