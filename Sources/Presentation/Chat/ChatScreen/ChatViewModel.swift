/// 文件说明：ChatViewModel，负责聊天页面状态管理、SSH 会话联动与 AI 对话编排。
import SwiftUI
import SwiftData
@preconcurrency import Citadel

/// ChatViewModel：
/// 作为 Chat 页面状态中枢，负责管理消息与输入状态、协调 SSH 连接，
/// 并驱动 AI/工具调用流程将中间结果实时回写到界面。
/// AI 任务生命周期由 TaskExecutionCoordinator 持有，确保离开页面后任务继续运行。

@MainActor
@Observable
final class ChatViewModel {
    var messages: [Message] = [] {
        didSet { derivedState = ChatDerivedState(messages: messages) }
    }
    /// 缓存的派生状态，由 messages 的 didSet 自动同步。
    private(set) var derivedState: ChatDerivedState = .empty
    /// 过滤掉 aiContext 系统消息后的展示列表，避免在 ForEach 中内联 filter 导致身份不稳定。
    var displayMessages: [Message] { derivedState.displayMessages }
    var inputText: String = ""
    var isProcessing: Bool = false
    var isConnected: Bool = false
    var isReconnecting: Bool = false
    var error: String?
    var pendingToolCall: ToolCall?
    var showConfirmation: Bool = false
    /// 当前待审批请求（携带预览与建议规则），驱动 ApprovalCardView 渲染。
    var pendingConfirmationRequest: ConfirmationRequest?
    /// 审批卡片 sheet 展示状态。
    var showApprovalCard = false
    /// needsConfirmation 超时绝对时间戳，供审批卡片显示倒计时。
    var confirmationDeadline: Date?
    /// 直连模式待审批请求（代理发起；nil 表示无待决审批）。
    var directPermissionRequest: ACPPermissionRequest?
    var isContextCompressing: Bool = false
    var activeReasoningText: String = ""
    var activeContentText: String = ""
    var isStreaming: Bool = false
    var isReasoningActive: Bool = false
    /// 流式滚动触发计数器，每次流式回调递增，供 ScrollTriggerView 监听以触发滚动。
    var streamingScrollTrigger: UInt = 0
    /// 直连模式流式滚动节流任务，避免每个 chunk 都触发一次 UI 滚动更新。
    var directStreamScrollTask: Task<Void, Never>?
    /// 正在处理、还没有结果的工具调用。
    var activeSteps: [ActiveToolStep] = []
    /// 与 AI 服务的连接出了问题，正在重试。
    var isRetrying: Bool = false
    /// 编码代理流式事件（已解析）。
    var agentStreamEvents: [AgentStreamEvent] = []
    /// 是否正在执行编码代理。
    var isAgentExecuting: Bool = false
    /// 用户选中的待上传附件列表（UI 展示用）。
    var attachments: [FileAttachment] = []
    /// 已发送但尚未上传完成的附件，跨消息保持可用直到上传成功。
    var pendingAttachments: [FileAttachment] = []
    /// 当前处于排队等待状态的消息 ID 集合（显示为半透明虚幻样式）。
    var queuedMessageIDs: Set<UUID> = []
    /// 进行中的回复在回答哪条消息。
    private var answeringMessageID: UUID?
    /// 已发出、正在保存、还没有进入 coordinator 队列的消息 ID。
    /// 从这里去掉就不会再入队，撤回和断开连接都靠它。
    var pendingEnqueueMessageIDs: Set<UUID> = []
    /// 最近一条消息的保存和入队，前面的都排在它之前。
    var deferredEnqueueTask: Task<Void, Never>?
    /// 撤回的消息。数据库里要过一会儿才删掉，这期间重新加载不能让它们再出现。
    private var recalledMessageIDs: Set<UUID> = []
    /// 用户消息持久化任务句柄（按消息 ID）。撤回时先等待写入完成再删除，
    /// 防止「删除跑在插入前 → 消息复活」。持久化完成后自移除。
    var messagePersistTasks: [UUID: Task<Void, Never>] = [:]
    // MARK: - 直连模式协调器

    /// 直连 session 协调器，负责逻辑层编排。
    var directSessionCoordinator: DirectSessionCoordinator

    /// 直连 session 事件消费任务。
    var directEventTask: Task<Void, Never>?

    /// Agent 选择器与目录浏览器协调器。
    var agentPicker: AgentPickerCoordinator

    /// 直连模式配置面板显示状态（纯 UI 状态）。
    var showDirectModeConfigSheet = false

    /// 直连模式统一展示状态，供页面与组件消费。
    var directModePresentation: DirectModePresentationState {
        .build(from: directSessionCoordinator.state)
    }

    // MARK: - 语音识别（转发到 SpeechInputCoordinator）

    var isSpeechAvailable: Bool {
        guard !directModePresentation.isActive else { return false }
        return speechCoordinator.isAvailable
    }

    var isSpeechListening: Bool { speechCoordinator.isListening }

    var speechState: SpeechRecognitionState { speechCoordinator.state }

    func toggleSpeechRecognition() async {
        if let newText = await speechCoordinator.toggle(currentText: inputText) {
            inputText = newText
        }
    }

    func syncSpeechState() {
        speechCoordinator.syncPartialText(to: &inputText)
    }

    /// 供进度视图获取服务器信息。
    var serverInfo: Server { server }

    var server: Server
    /// 服务器 ID（唯一键，替代旧的 conversationID）。
    var serverID: UUID { server.id }
    let store: SwiftDataStore
    let sshManager: SSHSessionManager
    let aiService: AIServiceProtocol
    private let toolRegistry: ToolRegistryProtocol
    let keychainService: KeychainServiceProtocol
    let taskCoordinator: TaskExecutionCoordinator
    /// 这台服务器的长期记忆，聊天菜单里可以查看。
    let memoryService: MemoryService
    let speechCoordinator: SpeechInputCoordinator
    /// 授权策略仓储（供服务器信息页的 Trusted Actions 管理使用）。
    let approvalPolicyStore: ApprovalPolicyStore

    /// 初始化聊天视图模型并注入业务依赖。
    init(server: Server, store: SwiftDataStore, sshManager: SSHSessionManager, aiService: AIServiceProtocol, toolRegistry: ToolRegistryProtocol, keychainService: KeychainServiceProtocol, taskCoordinator: TaskExecutionCoordinator, memoryService: MemoryService, speechCoordinator: SpeechInputCoordinator, approvalPolicyStore: ApprovalPolicyStore) {
        self.server = server
        self.store = store
        self.sshManager = sshManager
        self.aiService = aiService
        self.toolRegistry = toolRegistry
        self.keychainService = keychainService
        self.taskCoordinator = taskCoordinator
        self.memoryService = memoryService
        self.speechCoordinator = speechCoordinator
        self.approvalPolicyStore = approvalPolicyStore
        let iconData = FlagImageRenderer.resolveServerIconData(server: server, size: 300)
        self.serverIconData = iconData
        self.serverIconImage = iconData.flatMap { ImageUtils.makeSwiftUIImage(from: $0) }

        self.directSessionCoordinator = DirectSessionCoordinator()
        self.agentPicker = Self.makeAgentPickerCoordinator(
            sshManager: sshManager,
            server: server,
            taskCoordinator: taskCoordinator
        )
        bindCoordinators()
        startDirectSessionEventConsumption()
    }

    /// VM 由 DependencyContainer 按 serverID 缓存，移除时仅从字典删除、不主动 cancel 这些长存任务。
    /// directEventTask 全程无人取消，普通模式断开后会泄漏。
    /// deinit 作为安全网，统一取消所有长存任务。用 isolated deinit 在 MainActor 上执行，
    /// 以合法访问 MainActor 隔离的 Task 属性（普通 nonisolated deinit 无法访问它们）。
    isolated deinit {
        directEventTask?.cancel()
        deferredEnqueueTask?.cancel()
        directStreamScrollTask?.cancel()
    }

    /// 当前会话是否有活跃的后台 AI 任务。
    var hasActiveBackgroundTask: Bool {
        taskCoordinator.hasActiveTask(for: serverID)
    }

    // MARK: - Context Break

    /// 接在同一方的话或步骤后面、不重复显示头像的消息 ID（转发 derivedState 缓存）。
    var idsWithoutAvatar: Set<UUID> { derivedState.idsWithoutAvatar }

    /// break 之前的消息 ID 集合（用于 UI 透明度判断），O(1) 查找（转发 derivedState 缓存）。
    var messageIDsBeforeBreak: Set<UUID> { derivedState.messageIDsBeforeBreak }

    /// 是否可以触发 context break
    var canTriggerContextBreak: Bool {
        return !isProcessing && !isAgentExecuting && queuedMessageIDs.isEmpty
    }

    /// 每次清理上下文后整理记忆的结果，显示在那条分隔线下面。
    private(set) var learningResults: [UUID: MemoryService.LearningResult] = [:]

    /// 清理上下文：插入分隔消息，模型不再看到它之前的对话。其中值得长期记住的整理进记忆。
    func triggerContextBreak() async {
        guard canTriggerContextBreak else { return }

        // 1. 插入 contextBreak 分隔消息
        let breakMessage = Message(
            role: .system,
            content: "",
            systemMessageType: .contextBreak
        )
        messages.append(breakMessage)

        // 2. 持久化
        try? await store.addMessage(breakMessage, toServer: serverID)

        // 3. 整理记忆，不等它完成
        Task { await learn(beforeBreak: breakMessage.id) }

        // 4. 触觉反馈
        HapticFeedback.contextBreak()

        // 5. 直连模式切换到新的 ACP session
        if directModePresentation.isActive {
            _ = await directSessionCoordinator.rotateAfterContextBreak()
        }
    }

    /// 从一次清理上下文之前的那段对话里整理记忆。
    func learn(beforeBreak breakID: UUID) async {
        // 清理完就锁屏或切走很常见，向系统多要一点时间整理完
        let keepAlive = BackgroundKeepAlive()
        keepAlive.beginBackgroundKeepAlive()
        defer { keepAlive.endBackgroundKeepAlive() }
        learningResults[breakID] = nil
        // 从数据库读这段对话，界面上可能只加载了最近一页
        let stored = (try? await store.fetchMessages(forServer: serverID)) ?? messages
        let conversation = ExecuteNaturalLanguageCommandUseCase.currentContext(in: Array(stored.prefix { $0.id != breakID }))
        let result = await memoryService.learn(from: conversation, for: serverID)
        guard result != .nothingNew else { return }
        learningResults[breakID] = result
        streamingScrollTrigger &+= 1
    }

    /// 服务器图标数据（初始化时一次性解析并缓存），用于通知等场景。
    let serverIconData: Data?
    /// 服务器图标 SwiftUI Image（初始化时一次性解码并缓存），用于聊天气泡头像显示。
    let serverIconImage: Image?

    /// 分页大小。
    private let pageSize = 100
    /// 是否还有更早的消息可加载。
    private(set) var hasOlderMessages = true
    /// 是否正在加载更早的消息（防止并发加载）。
    private(set) var isLoadingOlderMessages = false
    /// prepend 标记，供 View 层区分 append/prepend 滚动行为。
    private(set) var isPrependingMessages = false

    /// 打开聊天页面时调用：加载当前服务器消息，并开始接收任务的进度，直到 `detachObserver`。
    /// 若无历史消息则写入初始系统消息。
    func loadMessages() async {
        do {
            let shown = savedMessageIDs
            let loaded = try await store.fetchRecentMessages(forServer: serverID, limit: pageSize)
            hasOlderMessages = loaded.count >= pageSize
            if loaded.isEmpty {
                let systemMsg = Message(role: .system, content: String(localized: "Connected to \(server.name) (\(server.host))", bundle: LanguageSettings.currentBundle), systemMessageType: .info)
                try await store.addMessage(systemMsg, toServer: serverID)
                show([systemMsg], replacing: shown)
            } else {
                show(loaded, replacing: shown)
                // 检测并恢复异常中断的直连模式（App 被杀时 exitDirectMode 未执行）
                await recoverOrphanedDirectModeState()
            }
        } catch {
            self.error = error.localizedDescription
        }

        // 页面关着的时候没有收到通知，任务可能已经开始、结束，或者换成了下一条
        removeStaleQueueMarks()
        isProcessing = hasActiveBackgroundTask
        if isProcessing {
            arrangeMessages(isReplying: true)
        } else if !directSessionCoordinator.hasActiveSession {
            // 直连代理的进度由直连会话自己维护，不在这里清理
            removeLoadingMessages()
            clearTransientStreamingState()
        }
        // 和上面的检查之间没有 `await`，不会错过任务结束的通知。页面已经关掉时不再接收
        if !Task.isCancelled { attachObserver() }
    }

    // MARK: - 分页加载

    /// 加载更早的消息（向上翻页）。
    func loadOlderMessages() async {
        guard hasOlderMessages, !isLoadingOlderMessages else { return }
        guard let firstMessage = messages.first else { return }

        isLoadingOlderMessages = true
        defer { isLoadingOlderMessages = false }

        do {
            let older = try await store.fetchOlderMessages(
                forServer: serverID,
                limit: pageSize,
                beforeTimestamp: firstMessage.timestamp,
                beforeID: firstMessage.id
            )
            // 读取期间列表整个重新加载过，这一页接不上了
            guard messages.first?.id == firstMessage.id else { return }

            if older.isEmpty {
                hasOlderMessages = false
                return
            }

            isPrependingMessages = true
            messages.insert(contentsOf: older, at: 0)
            isPrependingMessages = false

            if older.count < pageSize {
                hasOlderMessages = false
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: - 直连模式恢复

    /// 检测 App 异常退出导致的孤立直连模式状态，补注系统消息通知 AI。
    /// 逆序扫描消息，找到最后一条 suggest_agent_connection 的 "Session paused" 结果，
    /// 检查其后是否有退出通知（"[Context] Direct session" 摘要或 "returned to ConchTalk" 系统消息）。
    private func recoverOrphanedDirectModeState() async {
        // 找到最后一条进入直连模式的 tool result
        guard let lastEntryIndex = messages.lastIndex(where: {
            $0.role == .command
            && $0.toolCall?.toolName == "suggest_agent_connection"
            && $0.toolOutput?.contains("Session paused") == true
        }) else { return }

        // 检查该消息之后是否已有退出通知
        let hasExitNotice = messages[lastEntryIndex...].contains(where: { msg in
            // injectDirectModeSummary / 恢复逻辑 注入的隐藏 AI 上下文
            (msg.role == .system && msg.systemMessageType == .aiContext
                && (msg.content.hasPrefix("[Context] Direct session")
                    || msg.content.contains("Previous direct agent session was interrupted")))
            // exitDirectMode 注入的系统消息（匹配所有语言）
            || (msg.role == .system && msg.systemMessageType == .info
                && msg.content.contains("ConchTalk AI"))
        })

        guard !hasExitNotice else { return }

        // 补注恢复消息
        await appendAIContextMessage(
            "[Context] Previous direct agent session was interrupted (app terminated). Returned to ConchTalk AI mode. Continue helping the user normally."
        )
    }

    // MARK: - 状态清理辅助

    /// 清理加载中的占位消息。
    func removeLoadingMessages() {
        messages.removeAll { $0.isLoading }
    }

    /// 清理审批弹窗状态。
    func clearPendingInteractionState() {
        showConfirmation = false
        showApprovalCard = false
        pendingConfirmationRequest = nil
        confirmationDeadline = nil
        pendingToolCall = nil
        directPermissionRequest = nil
    }

    /// 清理流式阶段的瞬时 UI 状态。
    func clearTransientStreamingState() {
        isStreaming = false
        isReasoningActive = false
        activeReasoningText = ""
        activeContentText = ""
        activeSteps = []
        isRetrying = false
        isContextCompressing = false
        agentStreamEvents = []
        isAgentExecuting = false
        directStreamScrollTask?.cancel()
        directStreamScrollTask = nil
    }

    /// 直连模式执行中插入占位 assistant 消息，让流式事件有渲染载体。还在排队的消息排在它后面。
    func ensureDirectModeLoadingMessage() {
        guard !messages.contains(where: { $0.isLoading }) else { return }
        let source = directModePresentation.agentName.map { MessageSource.directAgent(agentName: $0) }
        messages.append(Message(role: .assistant, content: "", isLoading: true, source: source))
        arrangeMessages(isReplying: true)
    }

    /// 节流 direct mode 的滚动触发，避免每个 token 都驱动一次 ScrollView 更新。
    func scheduleDirectStreamScroll() {
        guard directStreamScrollTask == nil else { return }
        directStreamScrollTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard let self, !Task.isCancelled else { return }
            self.streamingScrollTrigger &+= 1
            self.directStreamScrollTask = nil
        }
    }

    /// 从 SwiftData 重新加载当前服务器的全部消息。
    func reloadMessagesFromStore() async {
        do {
            let shown = savedMessageIDs
            let loaded = try await store.fetchMessages(forServer: serverID)
            guard !loaded.isEmpty else { return }
            show(loaded, replacing: shown)
            hasOlderMessages = false
        } catch {
            print("[ChatVM] Failed to reload messages: \(error)")
        }
    }

    /// 界面上应该能从数据库读到的消息。排队等直连代理的还没有保存，不算在内。
    private var savedMessageIDs: Set<UUID> {
        Set(messages.map(\.id)).subtracting(queuedDirectMessages.map(\.id))
    }

    /// 换成从数据库读到的消息。进行中的回复、还没存好的消息不在 `loaded` 里，保留在最后。
    /// - Parameter shown: 开始读取时的 `savedMessageIDs`。不在里面的也要保留。
    private func show(_ loaded: [Message], replacing shown: Set<UUID>) {
        let stored = Set(loaded.map(\.id))
        let unsaved = messages.filter {
            !stored.contains($0.id) && ($0.isLoading || !shown.contains($0.id) || messagePersistTasks[$0.id] != nil)
        }
        messages = loaded.filter { !recalledMessageIDs.contains($0.id) } + unsaved
    }

    // MARK: - 协调器初始化与回调绑定

    static func makeAgentPickerCoordinator(
        sshManager: SSHSessionManager,
        server: Server,
        taskCoordinator: TaskExecutionCoordinator
    ) -> AgentPickerCoordinator {
        AgentPickerCoordinator(
            sshManager: sshManager,
            server: server,
            taskCoordinator: taskCoordinator
        )
    }

    func bindCoordinators() {
        agentPicker.bind(
            onSystemMessage: { [weak self] text, type in
                self?.appendSystemMessage(text, type: type)
            },
            onConfirmConnection: { [weak self] agent, cwd in
                guard let self else { return }
                Task {
                    await self.directSessionCoordinator.connect(
                        agent: agent,
                        cwd: cwd,
                        sshClient: await self.resolveSSHClient(),
                        currentMessageCount: self.messages.count,
                        resumeServerID: self.serverID
                    )
                }
            }
        )
    }

    // MARK: - SSH 客户端解析

    /// 从 SSHSessionManager 获取当前服务器的 Citadel SSHClient。
    private func resolveSSHClient() async -> SSHClient? {
        guard let nioClient = sshManager.getClient(for: serverID) else { return nil }
        return await nioClient.citadelClient
    }

    // MARK: - 直连 session 事件消费

    /// 启动事件流消费任务。
    /// 注意：闭包不长期持有强 self——挂起等待事件期间仅持有 weak self 与流本身。
    /// 否则 VM → coordinator → continuation → 本任务 → VM 构成引用环，VM 永不释放，
    /// isolated deinit 安全网也永不触发。
    func startDirectSessionEventConsumption() {
        // events 捕获为局部常量：AsyncStream 是值类型，持有它不会保活 coordinator；
        // 与现状语义一致（原实现也是在 for-await 开始时对流求值一次）。
        directEventTask = Task { [weak self, events = directSessionCoordinator.events] in
            for await event in events {
                guard let self, !Task.isCancelled else { break }
                await self.handleDirectSessionEvent(event)
            }
        }
    }

    /// 处理 DirectSessionCoordinator 发出的事件。
    func handleDirectSessionEvent(_ event: DirectSessionEvent) async {
        switch event {
        case .messageReady(let msg):
            if msg.role == .assistant {
                removeLoadingMessages()
            }
            agentStreamEvents = []
            // 排过队的消息轮到时，换掉它等待中的气泡
            arrangeMessages(adding: [msg], isReplying: messages.contains(where: \.isLoading))
            try? await store.addMessage(msg, toServer: serverID)
            streamingScrollTrigger &+= 1
        case .turnReady(let turn):
            // 进行中的卡片换成保存下来的消息，一次替换，不会闪一下
            arrangeMessages(adding: turn, isReplying: false)
            agentStreamEvents = []
            try? await store.addMessages(turn, toServer: serverID)
            streamingScrollTrigger &+= 1
        case .lifecycleChanged(let lifecycle):
            // 会话结束了，或者清空上下文后在换新的会话
            if lifecycle != .connected, lifecycle != .executing { returnQueuedDirectMessages() }
            switch lifecycle {
            case .executing:
                isAgentExecuting = true
                isStreaming = true
                ensureDirectModeLoadingMessage()
            case .connected:
                isAgentExecuting = false
                isStreaming = false
                directStreamScrollTask?.cancel()
                directStreamScrollTask = nil
                removeLoadingMessages()
                sendNextQueuedDirectMessage()
            case .idle:
                isAgentExecuting = false
                isStreaming = false
                isProcessing = false
                directStreamScrollTask?.cancel()
                directStreamScrollTask = nil
                removeLoadingMessages()
                agentStreamEvents = []
                directPermissionRequest = nil
            default:
                break
            }
        case .streamUpdate(let agentEvent):
            agentStreamEvents.merge(agentEvent)
            scheduleDirectStreamScroll()
        case .contextSummaryReady(let summary):
            let aiMsg = Message(role: .system, content: summary, systemMessageType: .aiContext)
            messages.append(aiMsg)
            try? await store.addMessage(aiMsg, toServer: serverID)
        case .metadataUpdated:
            break // state 已通过 directSessionCoordinator.state 可观察
        case .permissionRequested(let request):
            directPermissionRequest = request
        case .error(let errorText):
            appendSystemMessage(errorText, type: .error)
        case .sessionResumed(let agentName):
            appendSystemMessage(
                String(
                    format: String(localized: "Resumed your previous %@ session. Clear the context to start a new one.", bundle: LanguageSettings.currentBundle),
                    agentName
                ),
                type: .info
            )
        }
    }

    // MARK: - 排队消息管理

    /// 将消息标记为排队等待状态。
    func markAsQueued(_ messageID: UUID) {
        queuedMessageIDs.insert(messageID)
    }

    /// 去掉残留的排队标记：只有在队列里、正要入队、或者等着直连代理的消息才是在排队。
    func removeStaleQueueMarks() {
        let queued = Set(taskCoordinator.taskQueue.tasks(for: serverID).map(\.id))
        queuedMessageIDs.formIntersection(queued.union(pendingEnqueueMessageIDs).union(queuedDirectMessages.map(\.id)))
    }

    /// 一条消息开始执行：去掉排队标记，在它下面显示进行中的回复。
    func markAsExecuting(_ messageID: UUID) {
        queuedMessageIDs.remove(messageID)
        guard answeringMessageID != messageID else { return }
        answeringMessageID = messageID
        isProcessing = true
        arrangeMessages(isReplying: true)
    }

    /// 按实际执行的先后排列：已有的内容、进行中的回复、还没轮到的消息。
    /// - Parameters:
    ///   - added: 要加在已有内容后面的消息。已经在界面上的（排队的消息轮到了）移到这里。
    ///   - isReplying: 是否显示进行中的回复。它保持同一个 ID，进行中的步骤不会重新创建。
    func arrangeMessages(adding added: [Message] = [], isReplying: Bool) {
        let loading = messages.first(where: \.isLoading) ?? Message(role: .assistant, content: "", isLoading: true)
        let addedIDs = Set(added.map(\.id))
        let others = messages.filter { !$0.isLoading && !addedIDs.contains($0.id) }
        let settled = others.filter { !queuedMessageIDs.contains($0.id) }
        let waiting = others.filter { queuedMessageIDs.contains($0.id) }
        messages = settled + added + (isReplying ? [loading] : []) + waiting
    }

    /// 撤回排队中的消息：移除队列任务 + UI 消息 + 持久化记录。
    /// 任务已开始执行时撤回失败，静默保留消息（用户可见「没撤掉」）。
    func recallQueuedMessage(_ messageID: UUID) {
        guard queuedMessageIDs.contains(messageID) else { return }
        let removed = taskCoordinator.cancelQueuedTask(serverID: serverID, taskID: messageID)
        // 无论成败都摘掉排队标记
        queuedMessageIDs.remove(messageID)
        pendingEnqueueMessageIDs.remove(messageID)
        // removed == false 有两种情形：任务正在执行（撤回失败，保留消息）；尚未入队（撤回生效，之后不会再入队）
        if !removed && taskCoordinator.isExecutingTask(taskID: messageID, serverID: serverID) {
            return
        }
        recalledMessageIDs.insert(messageID)
        messages.removeAll { $0.id == messageID }
        let persistTask = messagePersistTasks.removeValue(forKey: messageID)
        Task { [store] in
            // 先等写入落盘，避免删除跑在插入前
            await persistTask?.value
            try? await store.deleteMessage(messageID)
        }
    }

    // MARK: - 排队等直连代理的消息

    /// 代理做完手上的才发给它的消息，按发送的先后。
    /// 发出之前只在界面上，不保存：普通 AI 从数据库读历史，不能读到还没发出的消息。
    private var queuedDirectMessages: [Message] {
        messages.filter { message in
            guard queuedMessageIDs.contains(message.id), case .directAgent = message.source else { return false }
            return true
        }
    }

    /// 发给直连的代理。它还在做上一轮，或者前面还有消息没轮到时，先排队。
    func sendToDirectAgent(_ text: String) {
        if queuedDirectMessages.isEmpty, directSessionCoordinator.sendPrompt(text) { return }
        let message = Message(role: .user, content: text, source: directModePresentation.chatMode.toMessageSource)
        messages.append(message)
        markAsQueued(message.id)
    }

    /// 上一轮结束了，发出排在最前面的一条。会话正在结束时发不出去，仍然排着，由 `returnQueuedDirectMessages` 收回。
    private func sendNextQueuedDirectMessage() {
        guard let next = queuedDirectMessages.first,
              directSessionCoordinator.sendPrompt(next.content, messageID: next.id) else { return }
        // 已经发出，不能再撤回
        queuedMessageIDs.remove(next.id)
    }

    /// 收回还没发出的消息：从聊天里去掉，文字放回输入框最前面，要不要再发、发给谁由用户决定。
    func returnQueuedDirectMessages() {
        let returned = queuedDirectMessages
        guard !returned.isEmpty else { return }
        let returnedIDs = Set(returned.map(\.id))
        queuedMessageIDs.subtract(returnedIDs)
        messages.removeAll { returnedIDs.contains($0.id) }
        inputText = (returned.map(\.content) + [inputText]).filter { !$0.isEmpty }.joined(separator: "\n")
    }
}
