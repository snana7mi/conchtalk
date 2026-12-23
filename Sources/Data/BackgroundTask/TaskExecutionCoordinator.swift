/// 文件说明：TaskExecutionCoordinator，编排 AI 任务的排队、执行、流式回调和生命周期管理。
import Foundation

/// TaskExecutionCoordinator：
/// App 级任务执行编排层，负责：
/// 1. 任务排队与 FIFO 调度（per-server 隔离）
/// 2. 执行上下文构建（via TaskExecutionContextFactory）
/// 3. 流式回调绑定与状态同步
/// 4. 工具审批与代理连接的挂起-恢复-超时流程
/// 5. 完成/取消/错误的善后处理
/// 6. 队列排空与下一任务启动
@MainActor @Observable
final class TaskExecutionCoordinator {

    // MARK: - Owned Components

    /// per-server FIFO 排队管理。
    let taskQueue: PerServerTaskQueue

    /// 流式状态快照存储与 observer 分发。
    let stateStore: TaskStreamingStateStore

    /// 任务生命周期管理（注册、取消、清理）。
    let lifecycleManager: TaskLifecycleManager

    /// 消息持久化仓储。
    private let messageRepository: ChatMessageRepository

    // MARK: - Dependencies

    /// 上下文工厂（构建 server context、tool registry、permission）。
    private let contextFactory: TaskExecutionContextFactory

    /// AI 服务。
    private let aiService: AIServiceProtocol

    /// 上下文压缩器（可选）。
    private let contextCompactor: ContextCompactor?

    /// 后台保活。
    let keepAlive: BackgroundKeepAlive

    /// Live Activity 管理器（第一梯队保活）。
    let liveActivity = LiveActivityManager()

    /// iOS 26 持续处理任务：用户发起的任务退到后台后继续运行（nil 时仅使用短时保活）。
    let continuedProcessing: ContinuedProcessingKeeper?

    /// 通知服务。
    private let notificationService: NotificationService

    /// subagent 角色注册表（供子 agent 编排器按名查找角色定义）。
    private let subagentRegistry: SubagentRegistry

    /// App 是否在前台。
    var isAppInForeground: Bool = true

    /// 批处理等待单台任务结束。键是用户消息 ID，与 enqueue 的 taskID 相同。
    private var promptWaiters: [UUID: CheckedContinuation<ServerPromptOutcome, Never>] = [:]

    /// 有活跃任务的服务器 ID（委托给 lifecycleManager）。
    var activeTaskServerIDs: Set<UUID> {
        lifecycleManager.activeTaskServerIDs
    }

    // MARK: - Init

    init(
        taskQueue: PerServerTaskQueue,
        stateStore: TaskStreamingStateStore,
        lifecycleManager: TaskLifecycleManager,
        messageRepository: ChatMessageRepository,
        contextFactory: TaskExecutionContextFactory,
        aiService: AIServiceProtocol,
        contextCompactor: ContextCompactor? = nil,
        keepAlive: BackgroundKeepAlive,
        notificationService: NotificationService,
        subagentRegistry: SubagentRegistry,
        continuedProcessing: ContinuedProcessingKeeper? = nil
    ) {
        self.taskQueue = taskQueue
        self.stateStore = stateStore
        self.lifecycleManager = lifecycleManager
        self.messageRepository = messageRepository
        self.contextFactory = contextFactory
        self.aiService = aiService
        self.contextCompactor = contextCompactor
        self.keepAlive = keepAlive
        self.notificationService = notificationService
        self.subagentRegistry = subagentRegistry
        self.continuedProcessing = continuedProcessing
        // 用户在系统持续处理 UI 中停止（或系统使其过期）→ 取消对应 AI 任务，保存部分输出。
        continuedProcessing?.onExpired = { [weak self] serverID in
            guard let self, self.lifecycleManager.hasActiveTask(for: serverID) else { return }
            self.cancelTask(for: serverID)
        }
    }

    // MARK: - Public API: Background Keep Alive

    /// 进入后台时申请短时保活。
    func beginBackgroundKeepAlive() {
        guard !lifecycleManager.activeTaskServerIDs.isEmpty else { return }
        keepAlive.beginBackgroundKeepAlive()
    }

    /// 结束短时保活任务（幂等）。
    func endBackgroundKeepAlive() {
        keepAlive.endBackgroundKeepAlive()
    }

    // MARK: - Public API: Queue Access

    /// 取消指定排队任务。
    /// - Returns: 是否真正从队列移除（false 表示该 ID 不在队列中——尚未入队或已开始执行）。
    @discardableResult
    func cancelQueuedTask(serverID: UUID, taskID: UUID) -> Bool {
        taskQueue.cancel(serverID: serverID, taskID: taskID)
    }

    // MARK: - Public API: Enqueue

    /// 将指令排入队列；若该服务器当前无活跃任务，则立即启动。
    /// - Parameter taskID: 任务 ID；传入触发该任务的用户消息 ID，使撤回/执行态判定与消息精确对应。
    func enqueueTask(
        taskID: UUID = UUID(),
        serverID: UUID,
        text: String,
        server: Server,
        messages: [Message],
        attachments: [FileAttachment] = []
    ) {
        let queued = QueuedTask(id: taskID, serverID: serverID, text: text, attachments: attachments)
        taskQueue.enqueue(queued)
        if !lifecycleManager.hasActiveTask(for: serverID) {
            dequeueAndExecuteNext(serverID: serverID, messages: messages, server: server)
        }
    }

    /// 在一台服务器上跑一条提示词并等待结束。
    /// 确认仍进入 `handleToolCallConfirmation(serverID:)`，按服务器分槽，不会把批准复制到其他服务器。
    func runPrompt(
        server: Server,
        prompt: String,
        history: [Message],
        onUserMessage: ((Message) -> Void)? = nil
    ) async -> ServerPromptOutcome {
        let user = Message(role: .user, content: prompt)
        onUserMessage?(user)
        var messages = history.filter { !$0.isLoading && $0.id != user.id }
        messages.append(user)
        try? await messageRepository.appendMessage(user, toServer: server.id)
        return await withCheckedContinuation { continuation in
            promptWaiters[user.id] = continuation
            enqueueTask(
                taskID: user.id,
                serverID: server.id,
                text: prompt,
                server: server,
                messages: messages
            )
        }
    }

    // MARK: - Public API: Cancel

    /// 取消指定服务器的任务。
    func cancelTask(for serverID: UUID) {
        cleanupContinuations(for: serverID)
        lifecycleManager.cancelTask(for: serverID)
    }

    /// 取消指定服务器的任务并等待其完成。
    func cancelAndWait(for serverID: UUID) async {
        cleanupContinuations(for: serverID)
        await lifecycleManager.cancelAndWait(for: serverID) { [weak self] in
            self?.cleanupTask(serverID: serverID)
        }
    }

    /// 取消指定服务器的所有任务，等待进入终态后返回。
    @discardableResult
    func cancelTasks(forServer serverID: UUID) async -> [UUID] {
        await lifecycleManager.cancelTasks(
            forServer: serverID,
            onPreCancel: { [weak self] sid in
                self?.cleanupContinuations(for: sid)
            },
            onForceCleanup: { [weak self] sid in
                self?.cleanupTask(serverID: sid)
            }
        )
    }

    // MARK: - Public API: Query

    /// 查询是否有活跃任务。
    func hasActiveTask(for serverID: UUID) -> Bool {
        lifecycleManager.hasActiveTask(for: serverID)
    }

    /// 指定任务是否正在执行（taskID == 触发它的用户消息 ID）。
    /// 供撤回逻辑区分「尚未入队」与「已 dequeue 正在执行」。
    func isExecutingTask(taskID: UUID, serverID: UUID) -> Bool {
        lifecycleManager.hasActiveTask(for: serverID)
            && stateStore.state(for: serverID)?.currentTaskID == taskID
    }

    // MARK: - Public API: Observer

    /// 注册/注销状态观察者。
    func setObserver(
        for serverID: UUID,
        emitCurrent: Bool = true,
        callback: ((TaskStreamingState) -> Void)?
    ) {
        stateStore.setObserver(for: serverID, callback: callback)
        if emitCurrent, let callback, let state = stateStore.state(for: serverID) {
            let didReconcile = reconcileExpired(for: serverID)
            if !didReconcile {
                callback(stateStore.state(for: serverID) ?? state)
            }
        }
    }

    // MARK: - Public API: Approval

    /// 统一的审批结果回传（替代旧 approveToolCall/denyToolCall 的内部逻辑）。
    func resolveToolCall(for serverID: UUID, outcome: CommandApproval) {
        reconcileExpiredApproval(for: serverID)
        resolveApprovalContinuation(for: serverID, result: outcome)
        continuedProcessing?.setSubtitle(serverID: serverID, ContinuedProcessingKeeper.workingSubtitle)
        stateStore.updateState(for: serverID) {
            $0.pendingToolCall = nil
            $0.pendingConfirmationRequest = nil
            $0.confirmationDeadline = nil
        }
        notifyStateChange(for: serverID)
    }

    /// 同意当前待审批工具调用（薄封装：仅此一次）。
    func approveToolCall(for serverID: UUID) {
        resolveToolCall(for: serverID, outcome: .approvedOnce)
    }

    /// 拒绝当前待审批工具调用（薄封装）。
    func denyToolCall(for serverID: UUID) {
        resolveToolCall(for: serverID, outcome: .denied)
    }

    /// 外部解决 Agent 连接模式选择。
    func resolveAgentConnection(for serverID: UUID, with result: AgentConnectionResult) {
        resolveAgentConnectionContinuation(for: serverID, result: result)
        stateStore.updateState(for: serverID) {
            $0.pendingAgentConnection = false
            $0.preferredAgentType = nil
            $0.agentCwd = nil
        }
    }

    // MARK: - Public API: Foreground Resume

    /// App 从后台恢复时调用，reconcile 过期审批和选择。
    func onForegroundResume() {
        keepAlive.endBackgroundKeepAlive()
        for serverID in lifecycleManager.activeServerIDs {
            let hadPendingTool = stateStore.state(for: serverID)?.pendingToolCall != nil
            reconcileExpired(for: serverID)
            let hasPendingTool = stateStore.state(for: serverID)?.pendingToolCall != nil
            if hadPendingTool && !hasPendingTool {
                notifyStateChange(for: serverID)
            }
        }
    }

    // MARK: - Internal: Dequeue & Execute

    /// 从队列取出下一条指令并启动执行；失败时继续尝试下一条。
    private func dequeueAndExecuteNext(serverID: UUID, messages: [Message], server: Server) {
        guard let next = taskQueue.dequeue(for: serverID) else { return }
        do {
            try startTask(
                taskID: next.id,
                serverID: serverID,
                text: next.text,
                messages: messages,
                server: server,
                attachments: next.attachments
            )
        } catch {
            // 启动失败（如 alreadyRunning），跳过并尝试下一条。批处理等待者不能因此挂起。
            resumePromptWaiter(
                next.id,
                outcome: .failure("Could not start the task.")
            )
            dequeueAndExecuteNext(serverID: serverID, messages: messages, server: server)
        }
    }

    /// 启动任务执行。
    private func startTask(
        taskID: UUID,
        serverID: UUID,
        text: String,
        messages: [Message],
        server: Server,
        attachments: [FileAttachment] = []
    ) throws {
        guard !lifecycleManager.hasActiveTask(for: serverID) else {
            throw BackgroundTaskError.alreadyRunning
        }

        // 初始化流式状态（携带当前执行任务 ID，供排队标记摘除与撤回判定使用）
        stateStore.initState(
            for: serverID,
            state: TaskStreamingState(isStreaming: true, currentTaskID: taskID)
        )

        let task = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.executeTask(
                taskID: taskID,
                serverID: serverID,
                text: text,
                messages: messages,
                server: server,
                attachments: attachments
            )
            // 排队的消息发出得早，执行却在这次运行之后，所以移到它写下的内容后面。
            // 要在通知界面之前完成，界面收到通知就会重新加载聊天记录
            let waiting = self.taskQueue.tasks(for: serverID).map(\.id)
            try? await self.messageRepository.moveMessagesToEnd(waiting, forServer: serverID)
            self.resumePromptWaiter(taskID, outcome: outcome)
            self.cleanupTask(serverID: serverID)
            // 任务完成后自动启动下一条排队指令
            await self.drainQueueAfterTaskCompletion(serverID: serverID, server: server)
        }

        lifecycleManager.registerTask(BackgroundTask(
            task: task,
            serverID: serverID,
            serverName: server.name,
            serverIconData: FlagImageRenderer.resolveServerIconData(server: server, size: 300)
        ))
        // 排队的消息轮到时，界面要马上显示它在执行，而不是等到模型开始回复
        stateStore.notifyObserver(for: serverID)

        // 用户在前台发起（或前台排队启动）的任务：申请持续处理，退到后台后可继续执行到完成。
        if isAppInForeground {
            continuedProcessing?.begin(serverID: serverID, serverName: server.name)
        }
    }

    // MARK: - Internal: Task Execution

    /// 执行一条用户消息时要带上的历史。
    ///
    /// 它前面的全部内容，加上它排队期间上一个任务做完的步骤和回答：那些的时间比它晚，但执行它时已经发生了。
    /// 不含它自己（由 AIService 追加），也不含在它之后发的、还没轮到的消息。
    /// 找不到这条消息时返回空历史，避免把边界不明的消息误当作上下文。
    nonisolated static func conversationHistory(
        before taskID: UUID,
        in messages: [Message]
    ) -> [Message] {
        guard let taskIndex = messages.firstIndex(where: { $0.id == taskID }) else {
            return []
        }
        let whileQueued = messages[(taskIndex + 1)...].filter { $0.role != .user }
        return (messages[..<taskIndex] + whileQueued).filter { !$0.isLoading }
    }

    private func executeTask(
        taskID: UUID,
        serverID: UUID,
        text: String,
        messages: [Message],
        server: Server,
        attachments: [FileAttachment] = []
    ) async -> ServerPromptOutcome {
        // 获取 SSH 客户端
        guard let sshClient = contextFactory.getClient(for: serverID) else {
            let message = SSHError.notConnected.localizedDescription
            try? await messageRepository.appendSystemMessage(
                String(localized: "Error: \(message)",
                       bundle: LanguageSettings.currentBundle),
                type: .error,
                toServer: serverID
            )
            return .failure(message)
        }

        // 解析权限
        let effectivePermissionLevel = contextFactory.resolvePermissionLevel(server: server)

        // 构建任务级工具，模型看到的和实际能执行的是同一份
        let (effectiveToolRegistry, taskAIService) = contextFactory.makeTaskTools(serverID: serverID, aiService: aiService)

        // 创建用例
        let useCase = ExecuteNaturalLanguageCommandUseCase(
            aiService: taskAIService,
            sshClient: sshClient,
            toolRegistry: effectiveToolRegistry,
            serverID: serverID,
            permissionLevel: effectivePermissionLevel,
            approvalPolicyStore: contextFactory.approvalPolicyStore,
            approvalPreviewBuilder: contextFactory.approvalPreviewBuilder
        )

        useCase.attachments = attachments
        useCase.serverName = server.name
        useCase.contextCompactor = contextCompactor
        useCase.maxContextTokens = AISettings.loadMaxContextTokens()

        // 构建服务器上下文
        let serverContext = await contextFactory.buildServerContext(
            serverID: serverID,
            server: server
        )

        // 注入 subagent 编排器：复用主审批通道（parentConfirm = handleToolCallConfirmation），
        // 并行确认经 SubagentApprovalGate 串行化，避免 per-server 单槽 continuation 互相覆盖。
        let subagentApprovalGate = SubagentApprovalGate()
        useCase.subagentRunner = SubagentRunner(
            aiService: aiService,
            sshClient: sshClient,
            baseToolRegistry: effectiveToolRegistry,
            registry: subagentRegistry,
            serverID: serverID,
            permissionLevel: effectivePermissionLevel,
            serverContext: serverContext,
            approvalGate: subagentApprovalGate,
            parentConfirm: { [weak self] request in
                guard let self else { return .denied }
                return await self.handleToolCallConfirmation(serverID: serverID, request: request)
            },
            approvalPolicyStore: contextFactory.approvalPolicyStore,
            approvalPreviewBuilder: contextFactory.approvalPreviewBuilder,
            maxConcurrent: BoundedParallelMap.defaultMaxConcurrent
        )

        // 绑定回调
        bindUseCaseCallbacks(useCase: useCase, serverID: serverID)

        // 执行 agentic loop
        do {
            let filteredMessages = Self.conversationHistory(before: taskID, in: messages)
            // 直接 await：useCase 是 nonisolated，本就在 MainActor 之外执行，无需 Task.detached；
            // 而 detached 会切断结构化并发的取消传播——外层 Task 被取消时，detached 子任务收不到
            // 取消标志，AI/SSH 实际工作仍会继续跑。直接 await 让取消正确传到 execute 内部。
            let resultMessages = try await useCase.execute(
                userMessage: text,
                conversationHistory: filteredMessages,
                serverContext: serverContext
            )

            guard lifecycleManager.hasActiveTask(for: serverID) else { return .failure("Cancelled") }

            // 持久化结果消息
            try? await messageRepository.appendMessages(resultMessages, toServer: serverID)

            // 后处理
            if let bgTask = lifecycleManager.task(for: serverID) {
                await postProcessTask(
                    serverID: serverID,
                    resultMessages: resultMessages,
                    hadWriteOperations: useCase.hadWriteOperations,
                    serverName: bgTask.serverName,
                    serverIconData: bgTask.serverIconData
                )
            }
            return ServerPromptOutcome(succeeded: true, assistantText: Self.closingText(of: resultMessages) ?? "", errorSummary: nil)
        } catch is CancellationError {
            print("[TEC] Task cancelled for server \(serverID)")
            if lifecycleManager.hasActiveTask(for: serverID) {
                await saveUnfinishedRun(useCase.recordedMessages, serverID: serverID)
            }
            return .failure("Cancelled")
        } catch {
            guard lifecycleManager.hasActiveTask(for: serverID) else { return .failure(error.localizedDescription) }
            print("[TEC] Task error for server \(serverID): \(error)")
            await saveUnfinishedRun(useCase.recordedMessages, serverID: serverID)
            try? await messageRepository.appendSystemMessage(
                String(localized: "Error: \(error.localizedDescription)",
                       bundle: LanguageSettings.currentBundle),
                type: .error,
                toServer: serverID
            )
            return .failure(error.localizedDescription)
        }
    }

    /// 中途停下时保存已经完成的步骤，以及屏幕上还没说完的话。
    private func saveUnfinishedRun(_ recorded: [Message], serverID: UUID) async {
        var messages = recorded
        if let state = stateStore.state(for: serverID) {
            let partialContent = state.activeContentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !partialContent.isEmpty {
                messages.append(Message(
                    role: .assistant,
                    content: partialContent,
                    reasoningContent: state.activeReasoningText.isEmpty ? nil : state.activeReasoningText
                ))
            }
        }
        try? await messageRepository.appendMessages(messages, toServer: serverID)
    }

    // MARK: - Internal: Callback Binding

    /// 将流式回调绑定到用例上，更新 stateStore 并分发通知。
    private func bindUseCaseCallbacks(
        useCase: ExecuteNaturalLanguageCommandUseCase,
        serverID: UUID
    ) {
        useCase.onToolCallNeedsConfirmation = { [weak self] request in
            guard let self else { return .denied }
            return await self.handleToolCallConfirmation(serverID: serverID, request: request)
        }

        useCase.onAgentConnectionSuggested = { [weak self] preferredAgent, cwd in
            guard let self else { return .cancelled }
            return await self.handleAgentConnectionRequest(
                serverID: serverID,
                preferredAgent: preferredAgent,
                cwd: cwd
            )
        }

        useCase.onReasoningUpdate = { [weak self] accumulated in
            guard let self, self.lifecycleManager.hasActiveTask(for: serverID) else { return }
            self.stateStore.updateState(for: serverID) {
                $0.activeReasoningText = accumulated
                $0.isReasoningActive = true
            }
            self.stateStore.scheduleNotify(for: serverID)
            self.continuedProcessing?.heartbeat(serverID: serverID)
        }

        useCase.onContentUpdate = { [weak self] accumulated in
            guard let self, self.lifecycleManager.hasActiveTask(for: serverID) else { return }
            self.stateStore.updateState(for: serverID) {
                $0.activeContentText = accumulated
                $0.isReasoningActive = false
            }
            self.stateStore.scheduleNotify(for: serverID)
            self.continuedProcessing?.heartbeat(serverID: serverID)
        }

        useCase.onAgentStreamEvents = { [weak self] events in
            guard let self, self.lifecycleManager.hasActiveTask(for: serverID) else { return }
            self.stateStore.updateState(for: serverID) {
                for event in events { $0.agentStreamEvents.merge(event) }
                if let last = events.last {
                    if case .completed = last {
                        $0.isAgentExecuting = false
                    } else {
                        $0.isAgentExecuting = true
                    }
                }
            }
            self.stateStore.scheduleNotify(for: serverID)
        }

        useCase.onToolStep = { [weak self] event in
            guard let self, self.lifecycleManager.hasActiveTask(for: serverID) else { return }
            self.stateStore.updateState(for: serverID) { $0.activeSteps.apply(event) }
            self.stateStore.scheduleNotify(for: serverID)
            self.continuedProcessing?.heartbeat(serverID: serverID)
        }

        useCase.onRetrying = { [weak self] active in
            guard let self, self.lifecycleManager.hasActiveTask(for: serverID) else { return }
            self.stateStore.updateState(for: serverID) { $0.isRetrying = active }
            self.stateStore.scheduleNotify(for: serverID)
        }

        useCase.onContextCompressing = { [weak self] active in
            guard let self, self.lifecycleManager.hasActiveTask(for: serverID) else { return }
            self.stateStore.updateState(for: serverID) { $0.isContextCompressing = active }
            self.notifyStateChange(for: serverID)
        }

        useCase.onIntermediateMessage = { [weak self] message in
            guard let self, self.lifecycleManager.hasActiveTask(for: serverID) else { return }
            Task {
                try? await self.messageRepository.appendMessage(message, toServer: serverID)
            }
            self.stateStore.updateState(for: serverID) {
                $0.latestIntermediateMessage = message
                // 和消息一起推送，聊天里「进行中」直接变成结果，中间不会空一下
                if let call = message.toolCall { $0.activeSteps.remove(callID: call.id) }
                $0.activeContentText = ""
                $0.activeReasoningText = ""
                $0.isReasoningActive = false
                $0.agentStreamEvents = []
            }
            self.notifyStateChange(for: serverID)
            self.continuedProcessing?.advance(
                serverID: serverID,
                subtitle: ContinuedProcessingKeeper.subtitle(for: message)
            )

            // 无持续处理任务时，后台只保活到当前轮结果落盘
            if !self.isAppInForeground, self.continuedProcessing?.isRunning(serverID: serverID) != true {
                self.keepAlive.endBackgroundKeepAlive()
            }
        }
    }

    // MARK: - Internal: Tool Call Confirmation

    private func handleToolCallConfirmation(
        serverID: UUID,
        request: ConfirmationRequest
    ) async -> CommandApproval {
        guard lifecycleManager.hasActiveTask(for: serverID) else { return .denied }

        // 更新 stateStore：同时承载 toolCall 与完整 ConfirmationRequest（预览 + 建议规则）。
        let deadline = Date().addingTimeInterval(Self.defaultApprovalTimeoutSeconds)
        continuedProcessing?.setSubtitle(serverID: serverID, ContinuedProcessingKeeper.awaitingApprovalSubtitle)
        stateStore.updateState(for: serverID) {
            $0.pendingToolCall = request.toolCall
            $0.pendingConfirmationRequest = request
            $0.confirmationDeadline = deadline
        }
        notifyStateChange(for: serverID)

        // 等待审批
        let result = await waitForApproval(serverID: serverID)

        // 清理状态
        stateStore.updateState(for: serverID) {
            $0.pendingToolCall = nil
            $0.pendingConfirmationRequest = nil
            $0.confirmationDeadline = nil
        }

        return result
    }

    // MARK: - Internal: Agent Connection

    private func handleAgentConnectionRequest(
        serverID: UUID,
        preferredAgent: String?,
        cwd: String?
    ) async -> AgentConnectionResult {
        guard lifecycleManager.hasActiveTask(for: serverID) else { return .cancelled }

        // 更新 stateStore
        stateStore.updateState(for: serverID) {
            $0.pendingAgentConnection = true
            $0.preferredAgentType = preferredAgent
            $0.agentCwd = cwd
        }
        notifyStateChange(for: serverID)

        // 等待连接决策
        let result = await waitForAgentConnection(serverID: serverID)

        // 清理状态
        stateStore.updateState(for: serverID) {
            $0.pendingAgentConnection = false
            $0.preferredAgentType = nil
            $0.agentCwd = nil
        }

        return result
    }

    // MARK: - Internal: Reconcile

    /// 检查并处理过期的审批请求（工具调用审批部分）。
    @discardableResult
    private func reconcileExpiredApproval(for serverID: UUID) -> Bool {
        guard approvalContinuations[serverID] != nil,
              let deadline = approvalDeadlines[serverID],
              Date() >= deadline else { return false }
        resolveApprovalContinuation(for: serverID, result: .expired)
        stateStore.updateState(for: serverID) {
            $0.pendingToolCall = nil
            $0.pendingConfirmationRequest = nil
            $0.confirmationDeadline = nil
        }
        notifyStateChange(for: serverID)
        return true
    }

    /// 统一 reconcile：检查所有过期的挂起请求。
    @discardableResult
    private func reconcileExpired(for serverID: UUID) -> Bool {
        var resolved = false
        // 检查过期审批
        if approvalContinuations[serverID] != nil,
           let deadline = approvalDeadlines[serverID],
           Date() >= deadline {
            resolveApprovalContinuation(for: serverID, result: .expired)
            stateStore.updateState(for: serverID) {
                $0.pendingToolCall = nil
                $0.pendingConfirmationRequest = nil
                $0.confirmationDeadline = nil
            }
            resolved = true
        }
        // 检查过期代理连接
        if agentConnectionContinuations[serverID] != nil,
           let deadline = agentConnectionDeadlines[serverID],
           Date() >= deadline {
            resolveAgentConnectionContinuation(for: serverID, result: .cancelled)
            stateStore.updateState(for: serverID) {
                $0.pendingAgentConnection = false
                $0.preferredAgentType = nil
                $0.agentCwd = nil
            }
            resolved = true
        }
        if resolved {
            notifyStateChange(for: serverID)
        }
        return resolved
    }

    // MARK: - Internal: Queue Drain

    /// 任务完成后，从持久化层加载最新消息，并启动下一条排队指令。
    private func drainQueueAfterTaskCompletion(serverID: UUID, server: Server) async {
        guard !taskQueue.isEmpty(for: serverID) else { return }
        guard !lifecycleManager.hasActiveTask(for: serverID) else { return }
        let latestMessages: [Message]
        do {
            latestMessages = try await messageRepository.reloadMessages(forServer: serverID)
        } catch {
            print("[TEC] drainQueue: 加载消息失败 \(error)")
            latestMessages = []
        }
        dequeueAndExecuteNext(serverID: serverID, messages: latestMessages, server: server)
    }

    // MARK: - Internal: Cleanup

    /// 结束批处理对这条任务的等待。没有等待者时什么都不做。
    private func resumePromptWaiter(_ taskID: UUID, outcome: ServerPromptOutcome) {
        guard let waiter = promptWaiters.removeValue(forKey: taskID) else { return }
        waiter.resume(returning: outcome)
    }

    private func cleanupTask(serverID: UUID) {
        cleanupContinuations(for: serverID)
        continuedProcessing?.finish(serverID: serverID)
        lifecycleManager.cleanupTask(
            for: serverID,
            stateStore: stateStore,
            keepAlive: keepAlive
        )
    }

    // MARK: - Internal: Notification

    private func notifyStateChange(for serverID: UUID) {
        stateStore.notifyObserver(for: serverID)

        guard let state = stateStore.state(for: serverID) else { return }

        let needsNotification = !isAppInForeground || !stateStore.hasObserver(for: serverID)
        guard needsNotification else { return }

        guard let bgTask = lifecycleManager.task(for: serverID) else { return }

        if let toolCall = state.pendingToolCall {
            notificationService.sendApprovalNotification(
                toolName: toolCall.explanation.isEmpty ? toolCall.toolName : toolCall.explanation,
                serverName: bgTask.serverName,
                serverIconData: bgTask.serverIconData,
                serverID: serverID
            )
        }
    }

    // MARK: - Post Processing

    /// 一次运行最后说的话：AI 的回复、ask_user 的问题，或者没有得到答案时的说明。
    /// 步骤之间说的话不算，它们不是结果。
    nonisolated static func closingText(of resultMessages: [Message]) -> String? {
        guard let last = resultMessages.last(where: { $0.systemMessageType != .aiContext }) else { return nil }
        if last.role == .command {
            return last.toolCall.flatMap { UserQuestion.from(toolCall: $0) }?.question
        }
        return last.content.isEmpty ? nil : last.content
    }

    /// 回复通知的预览。
    nonisolated static func replyNotificationPreview(for resultMessages: [Message]) -> String? {
        closingText(of: resultMessages).map { String($0.prefix(100)) }
    }

    /// 任务结束后善后：profile 刷新、通知发送。
    private func postProcessTask(
        serverID: UUID,
        resultMessages: [Message],
        hadWriteOperations: Bool,
        serverName: String,
        serverIconData: Data?
    ) async {
        // 对话中有写操作时，后台刷新系统 profile
        if hadWriteOperations {
            Task { @MainActor in
                await contextFactory.sshSessionManager.refreshSystemProfile(for: serverID)
            }
        }

        // 发送 AI 回复通知（用户不在页面时）
        let needsNotification = !isAppInForeground || !stateStore.hasObserver(for: serverID)
        if needsNotification, let preview = Self.replyNotificationPreview(for: resultMessages) {
            notificationService.sendReplyNotification(
                serverName: serverName,
                serverIconData: serverIconData,
                messagePreview: preview,
                serverID: serverID
            )
        }
    }

    // MARK: - Approval & Agent Connection

    /// 工具审批 continuation（keyed by serverID）。
    private var approvalContinuations: [UUID: CheckedContinuation<CommandApproval, Never>] = [:]
    /// 工具审批超时任务句柄。
    private var approvalTimeoutTasks: [UUID: Task<Void, Never>] = [:]
    /// 工具审批绝对截止时间（Layer 2：应对设备挂起时 Task.sleep 不触发的情况）。
    private var approvalDeadlines: [UUID: Date] = [:]

    /// 代理连接 continuation（keyed by serverID）。
    private var agentConnectionContinuations: [UUID: CheckedContinuation<AgentConnectionResult, Never>] = [:]
    /// 代理连接超时任务句柄。
    private var agentConnectionTimeoutTasks: [UUID: Task<Void, Never>] = [:]
    /// 代理连接绝对截止时间（Layer 2）。
    private var agentConnectionDeadlines: [UUID: Date] = [:]

    /// 默认审批超时时长（秒）。
    private static let defaultApprovalTimeoutSeconds: TimeInterval = 300

    /// 挂起等待工具审批结果。超时按没有人回应处理，不会执行。
    private func waitForApproval(
        serverID: UUID,
        timeoutSeconds: TimeInterval? = nil
    ) async -> CommandApproval {
        let timeout = timeoutSeconds ?? Self.defaultApprovalTimeoutSeconds

        return await withCheckedContinuation { continuation in
            self.approvalContinuations[serverID] = continuation
            self.approvalDeadlines[serverID] = Date().addingTimeInterval(timeout)

            // Layer 1: 超时任务（app 活跃时触发）
            self.approvalTimeoutTasks[serverID] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard !Task.isCancelled else { return }
                self?.resolveApprovalContinuation(for: serverID, result: .expired)
            }
        }
    }

    /// 唯一的 approval continuation resume 入口（one-shot）。
    private func resolveApprovalContinuation(for serverID: UUID, result: CommandApproval) {
        guard let continuation = approvalContinuations.removeValue(forKey: serverID) else { return }
        approvalTimeoutTasks.removeValue(forKey: serverID)?.cancel()
        approvalDeadlines.removeValue(forKey: serverID)
        continuation.resume(returning: result)
    }

    /// 挂起等待代理连接结果。超时自动取消。
    private func waitForAgentConnection(
        serverID: UUID,
        timeoutSeconds: TimeInterval? = nil
    ) async -> AgentConnectionResult {
        let timeout = timeoutSeconds ?? Self.defaultApprovalTimeoutSeconds

        return await withCheckedContinuation { continuation in
            self.agentConnectionContinuations[serverID] = continuation
            self.agentConnectionDeadlines[serverID] = Date().addingTimeInterval(timeout)

            // Layer 1: 超时任务（app 活跃时触发）
            self.agentConnectionTimeoutTasks[serverID] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard !Task.isCancelled else { return }
                self?.resolveAgentConnectionContinuation(for: serverID, result: .cancelled)
            }
        }
    }

    /// 唯一的 agent connection continuation resume 入口（one-shot）。
    private func resolveAgentConnectionContinuation(for serverID: UUID, result: AgentConnectionResult) {
        guard let continuation = agentConnectionContinuations.removeValue(forKey: serverID) else { return }
        agentConnectionTimeoutTasks.removeValue(forKey: serverID)?.cancel()
        agentConnectionDeadlines.removeValue(forKey: serverID)
        continuation.resume(returning: result)
    }

    /// 清理指定服务器的所有 continuation（以默认值 resume），取消超时任务。
    /// 用于任务取消/结束时防止 continuation 泄漏导致挂起。
    private func cleanupContinuations(for serverID: UUID) {
        // 审批
        if let continuation = approvalContinuations.removeValue(forKey: serverID) {
            approvalTimeoutTasks.removeValue(forKey: serverID)?.cancel()
            approvalDeadlines.removeValue(forKey: serverID)
            continuation.resume(returning: .denied)
        } else {
            approvalTimeoutTasks.removeValue(forKey: serverID)?.cancel()
            approvalDeadlines.removeValue(forKey: serverID)
        }

        // 代理连接
        if let continuation = agentConnectionContinuations.removeValue(forKey: serverID) {
            agentConnectionTimeoutTasks.removeValue(forKey: serverID)?.cancel()
            agentConnectionDeadlines.removeValue(forKey: serverID)
            continuation.resume(returning: .cancelled)
        } else {
            agentConnectionTimeoutTasks.removeValue(forKey: serverID)?.cancel()
            agentConnectionDeadlines.removeValue(forKey: serverID)
        }
    }
}
