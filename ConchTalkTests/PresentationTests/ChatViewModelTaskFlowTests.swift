/// 文件说明：ChatViewModelTaskFlowTests，覆盖发送与停止生成的基本状态流。
import Testing
@testable import ConchTalk
import Foundation
@preconcurrency import ACPModel

@Suite("ChatViewModel Task Flow")
@MainActor
struct ChatViewModelTaskFlowTests {
    /// 测试用超时错误。
    private struct WaitTimeoutError: Error {}

    /// 轮询等待条件满足，超时抛错。
    private func waitUntil(
        timeoutSeconds: TimeInterval = 3.0,
        condition: @MainActor () async throws -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw WaitTimeoutError()
    }

    @Test("navigation title and direct presentation derive from coordinator state")
    func navigationTitleAndDirectPresentation_followCoordinatorState() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer(name: "Tokyo", host: "1.2.3.4")
        try await store.saveServer(server)

        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        #expect(viewModel.navigationTitle == "Tokyo")
        #expect(viewModel.directModePresentation.modeState == .inactive)

        // 通过 coordinator 连接 agent 以改变展示状态
        let factory: DirectSessionCoordinator.SessionFactory = makeCoordinatorSessionFactory(
            [.success(displayName: "Codex")],
            probes: SessionProbePool()
        )
        let coordinator = DirectSessionCoordinator(sessionFactory: factory)
        viewModel.directSessionCoordinator = coordinator
        let agent = AgentInfo(type: .codex, path: "/usr/bin/codex", version: nil)
        await coordinator.connect(agent: agent, cwd: "/tmp/work")

        #expect(viewModel.navigationTitle == "Codex")
        #expect(viewModel.directModePresentation.agent == .init(name: "Codex", type: .codex))
        #expect(viewModel.directModePresentation.inputBar.mode == .direct)
    }

    @Test("sendMessage 在空输入且无附件时不追加消息")
    func sendMessage_emptyInputAndNoAttachments_noOp() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)

        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        let originalMessageCount = viewModel.messages.count

        viewModel.sendMessage()

        #expect(viewModel.messages.count == originalMessageCount)
        #expect(viewModel.isProcessing == false)
    }

    @Test("sendMessage 在普通模式会立即追加用户消息和 loading 消息")
    func sendMessage_normalModeAppendsUserAndLoadingMessage() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)

        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        viewModel.inputText = "hello"

        viewModel.sendMessage()

        #expect(viewModel.messages.count == 2)
        #expect(viewModel.messages.first?.role == .user)
        #expect(viewModel.messages.first?.content == "hello")
        #expect(viewModel.messages.last?.isLoading == true)
        #expect(viewModel.isProcessing == true)
    }

    @Test("sendMessage 在直连模式发送后清空输入框")
    func sendMessage_directModeClearsInputText() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)

        let factory: DirectSessionCoordinator.SessionFactory = makeCoordinatorSessionFactory(
            [.success(displayName: "OpenCode", promptBehavior: .waitForDisconnect)],
            probes: SessionProbePool()
        )
        let coordinator = DirectSessionCoordinator(sessionFactory: factory)

        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        viewModel.directSessionCoordinator = coordinator

        let agent = AgentInfo(type: .opencode, path: "/usr/bin/opencode", version: nil)
        await coordinator.connect(agent: agent, cwd: "/tmp/work")

        viewModel.inputText = "What can u help me"
        viewModel.sendMessage()

        #expect(viewModel.inputText.isEmpty)
    }

    @Test("clearTransientStreamingState + clearPendingInteractionState 会清理瞬时状态")
    func clearState_clearsTransientStreamingAndPendingState() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)

        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        viewModel.isProcessing = true
        viewModel.showConfirmation = true
        viewModel.pendingToolCall = TestFixtures.makeToolCall()
        viewModel.isStreaming = true
        viewModel.isReasoningActive = true
        viewModel.activeReasoningText = "thinking"
        viewModel.activeContentText = "typing"
        viewModel.activeSteps = [ActiveToolStep(call: TestFixtures.makeToolCall(), phase: .running(since: .now))]
        viewModel.isRetrying = true
        viewModel.agentStreamEvents = [.text("delta")]
        viewModel.isAgentExecuting = true
        viewModel.messages = [
            TestFixtures.makeMessage(role: .assistant, content: "", isLoading: true)
        ]

        viewModel.removeLoadingMessages()
        viewModel.clearPendingInteractionState()
        viewModel.clearTransientStreamingState()
        viewModel.isProcessing = false

        #expect(viewModel.messages.isEmpty)
        #expect(viewModel.showConfirmation == false)
        #expect(viewModel.pendingToolCall == nil)
        #expect(viewModel.isStreaming == false)
        #expect(viewModel.isReasoningActive == false)
        #expect(viewModel.activeReasoningText.isEmpty)
        #expect(viewModel.activeContentText.isEmpty)
        #expect(viewModel.activeSteps.isEmpty)
        #expect(viewModel.isRetrying == false)
        #expect(viewModel.agentStreamEvents.isEmpty)
        #expect(viewModel.isAgentExecuting == false)
        #expect(viewModel.isProcessing == false)
    }

    @Test("presentConfirmation 设置审批状态")
    func presentConfirmation_setsState() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)

        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        let toolCall = TestFixtures.makeToolCall()

        viewModel.presentConfirmation(toolCall)
        #expect(viewModel.showConfirmation == true)
        #expect(viewModel.pendingToolCall?.id == toolCall.id)
    }

    @Test("loadMessages 恢复孤立直连状态时写入隐藏 AI context")
    func loadMessages_orphanedDirectModeRecoveryUsesHiddenAIContext() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)

        let pausedToolCall = ToolCall(
            id: "tool-1",
            toolName: "suggest_agent_connection",
            argumentsJSON: Data("{}".utf8),
            explanation: "Connect to Codex"
        )
        let entry = Message(
            role: .command,
            content: "Session paused",
            toolCall: pausedToolCall,
            toolOutput: "Session paused",
            systemMessageType: nil
        )
        try await store.addMessage(entry, toServer: server.id)

        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        await viewModel.loadMessages()

        let aiContextMessages = viewModel.messages.filter { $0.systemMessageType == .aiContext }
        #expect(aiContextMessages.count == 1)
        #expect(aiContextMessages[0].content.contains("Previous direct agent session was interrupted"))
    }

    @Test("observer 收到携带 currentTaskID 的状态推送后摘除排队标记")
    func observerCallback_withCurrentTaskID_removesFromQueuedMessageIDs() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)

        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        let messageID = UUID()
        viewModel.markAsQueued(messageID)
        #expect(viewModel.queuedMessageIDs.contains(messageID))

        // 注册 observer 后手动构造携带 currentTaskID 的状态推送
        viewModel.attachObserver()
        viewModel.taskCoordinator.stateStore.initState(
            for: server.id,
            state: TaskStreamingState(isStreaming: true, currentTaskID: messageID)
        )
        viewModel.taskCoordinator.stateStore.notifyObserver(for: server.id)

        #expect(viewModel.queuedMessageIDs.isEmpty)
    }

    @Test("observer 把进行中的步骤和重试状态交给界面")
    func observerCallback_passesStepsAndRetry() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        let since = Date.now
        let steps = [ActiveToolStep(call: TestFixtures.makeToolCall(id: "a"), phase: .running(since: since), output: "50%")]

        viewModel.attachObserver()
        viewModel.taskCoordinator.stateStore.initState(
            for: server.id, state: TaskStreamingState(activeSteps: steps, isRetrying: true, isStreaming: true)
        )
        viewModel.taskCoordinator.stateStore.notifyObserver(for: server.id)

        #expect(viewModel.activeSteps.map(\.id) == ["a"])
        #expect(viewModel.activeSteps.first?.phase == .running(since: since))
        #expect(viewModel.activeSteps.first?.output == "50%")
        #expect(viewModel.isRetrying)
    }

    @Test("模型说完话还要执行步骤时，加载行移到这段话下面并保持同一个 ID")
    func observerCallback_keepsTheLoadingRowWhileStepsRemain() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        let loading = TestFixtures.makeMessage(role: .assistant, content: "", isLoading: true)
        // 排队的消息一直在最后
        let waiting = TestFixtures.makeMessage(role: .user, content: "next question")
        viewModel.messages = [TestFixtures.makeMessage(role: .user, content: "q"), loading, waiting]
        viewModel.markAsQueued(waiting.id)
        viewModel.attachObserver()

        func push(_ message: ConchTalk.Message, steps: [ActiveToolStep]) {
            viewModel.taskCoordinator.stateStore.initState(
                for: server.id,
                state: TaskStreamingState(activeSteps: steps, isStreaming: true, latestIntermediateMessage: message)
            )
            viewModel.taskCoordinator.stateStore.notifyObserver(for: server.id)
        }

        // 说完一段话，后面还有步骤
        let text = TestFixtures.makeMessage(role: .assistant, content: "Let me check.")
        push(text, steps: [ActiveToolStep(call: TestFixtures.makeToolCall())])
        #expect(viewModel.messages.map(\.id).suffix(3) == [text.id, loading.id, waiting.id])

        // 步骤结束，模型还会继续
        let step = TestFixtures.makeMessage(role: .command, toolCall: TestFixtures.makeToolCall())
        push(step, steps: [])
        #expect(viewModel.messages.map(\.id).suffix(3) == [step.id, loading.id, waiting.id])

        // 最后的回复后面没有步骤，加载行消失
        let answer = TestFixtures.makeMessage(role: .assistant, content: "All good.")
        push(answer, steps: [])
        #expect(viewModel.messages.map(\.id).suffix(2) == [answer.id, waiting.id])
        #expect(!viewModel.messages.contains { $0.isLoading })
    }

    @Test("排队的消息轮到时，在它下面显示进行中的回复，还没轮到的仍在最后")
    func queuedMessageShowsProgress() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)
        let aiService = MockAIService()
        aiService.streamingResponses = ["A", "B", "C"].map { [.content("answer \($0)"), .done] }
        let allowedReplies = LockedBox(0)
        aiService.streamingGate = { index in
            while allowedReplies.value <= index { try? await Task.sleep(for: .milliseconds(5)) }
        }
        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store, aiService: aiService)
        viewModel.sshManager.registerClientForTesting(serverID: server.id, client: NIOSSHClient())
        func rows() -> [String] { viewModel.messages.map { $0.isLoading ? "…" : $0.content } }

        for text in ["A", "B", "C"] {
            viewModel.inputText = text
            viewModel.sendMessage()
        }
        try await waitUntil {
            aiService.callCount("sendMessageStreaming") == 1 && viewModel.taskCoordinator.taskQueue.count(for: server.id) == 2
        }
        #expect(rows() == ["A", "…", "B", "C"])

        // B 开始执行，模型还没有回复
        allowedReplies.set(1)
        try await waitUntil { aiService.callCount("sendMessageStreaming") == 2 && rows().contains("…") }
        let expected = ["A", "answer A", "B", "…", "C"]
        #expect(rows() == expected)
        #expect(viewModel.isProcessing && viewModel.isStreaming)
        #expect(viewModel.queuedMessageIDs.count == 1)

        // 离开聊天再回来也一样
        viewModel.detachObserver()
        await viewModel.loadMessages()
        #expect(rows() == expected)

        allowedReplies.set(3)
        try await waitUntil { viewModel.canTriggerContextBreak }
        #expect(rows() == ["A", "answer A", "B", "answer B", "C", "answer C"])
    }

    @Test("syncAfterTaskCompletion 清除不在队列中的排队标记")
    func syncAfterTaskCompletion_purgesIDsNoLongerInQueue() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)

        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        let executedID = UUID()      // 已被 dequeue 执行完毕，不在队列中
        let stillQueuedID = UUID()   // 仍真实排队
        viewModel.markAsQueued(executedID)
        viewModel.markAsQueued(stillQueuedID)
        viewModel.taskCoordinator.taskQueue.enqueue(
            QueuedTask(id: stillQueuedID, serverID: server.id, text: "still queued")
        )

        await viewModel.syncAfterTaskCompletion()

        #expect(viewModel.queuedMessageIDs == [stillQueuedID])
    }

    @Test("recallQueuedMessage 撤回排队中的消息并删除持久化记录")
    func recallQueuedMessage_removesMessageFromStore() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)

        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        let mockAI = try #require(viewModel.aiService as? MockAIService)
        // 首任务用 suggest_agent_connection 挂起，让第二条消息真实停留在队列中
        mockAI.streamingResponses = [[
            .toolCall(TestFixtures.makeToolCall(
                id: "call_suggest",
                toolName: "suggest_agent_connection",
                arguments: ["agent": "opencode", "reason": "hold", "cwd": "/tmp"],
                explanation: "hold first task"
            )),
            .done,
        ]]
        viewModel.sshManager.registerClientForTesting(serverID: server.id, client: NIOSSHClient())

        // 发送第一条 → 启动并挂起在代理连接等待
        viewModel.inputText = "first"
        viewModel.sendMessage()
        // 注销 observer，避免 agentPicker 探测副作用干扰挂起窗口
        viewModel.detachObserver()
        try await waitUntil {
            viewModel.taskCoordinator.stateStore.state(for: server.id)?.pendingAgentConnection == true
        }

        // 发送第二条 → 排队
        viewModel.inputText = "second"
        viewModel.sendMessage()
        let queuedID = try #require(viewModel.queuedMessageIDs.first)
        try await waitUntil {
            viewModel.taskCoordinator.taskQueue.count(for: server.id) == 1
        }

        // 撤回第二条：队列 + UI + 持久化三处全部移除
        viewModel.recallQueuedMessage(queuedID)

        #expect(!viewModel.messages.contains(where: { $0.id == queuedID }))
        #expect(viewModel.taskCoordinator.taskQueue.isEmpty(for: server.id))
        #expect(viewModel.queuedMessageIDs.isEmpty)
        // 数据库里还没删掉时重新读取，也不会再出现
        await viewModel.reloadMessagesFromStore()
        #expect(!viewModel.messages.contains(where: { $0.id == queuedID }))
        try await waitUntil {
            let stored = (try? await store.fetchMessages(forServer: server.id)) ?? []
            return !stored.contains(where: { $0.id == queuedID })
        }

        // 清理挂起的首任务
        viewModel.taskCoordinator.cancelTask(for: server.id)
        try await waitUntil(timeoutSeconds: 5) {
            !viewModel.taskCoordinator.hasActiveTask(for: server.id)
        }
    }

    @Test("recallQueuedMessage 对正在执行的任务撤回失败并保留消息")
    func recallQueuedMessage_whileExecuting_keepsMessage() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)

        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        let message = TestFixtures.makeMessage(role: .user, content: "executing")
        viewModel.messages = [message]
        try await store.addMessage(message, toServer: server.id)
        viewModel.markAsQueued(message.id)

        // 构造「该消息对应任务正在执行」：注册保活任务 + currentTaskID 写入状态
        let holdTask = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        viewModel.taskCoordinator.lifecycleManager.registerTaskForTesting(serverID: server.id, task: holdTask)
        viewModel.taskCoordinator.stateStore.initState(
            for: server.id,
            state: TaskStreamingState(isStreaming: true, currentTaskID: message.id)
        )

        viewModel.recallQueuedMessage(message.id)

        // 撤回失败：消息保留在 UI 与 store，仅排队标记被摘除
        #expect(viewModel.messages.contains(where: { $0.id == message.id }))
        #expect(viewModel.queuedMessageIDs.isEmpty)
        let stored = try await store.fetchMessages(forServer: server.id)
        #expect(stored.contains(where: { $0.id == message.id }))

        holdTask.cancel()
    }

    @Test("入队完成前撤回：任务绝不入队，消息从 store 删除")
    func recallQueuedMessage_beforeEnqueueCompletes_messageNeverEnqueued() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)

        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        let mockAI = try #require(viewModel.aiService as? MockAIService)

        // 模拟已有活跃任务 → 消息走排队路径
        viewModel.isProcessing = true
        viewModel.inputText = "queued then recalled"
        viewModel.sendMessage()
        let queuedID = try #require(viewModel.queuedMessageIDs.first)

        // 同步立刻撤回：deferredEnqueueTask 尚未执行（当前 MainActor turn 未让出）
        viewModel.recallQueuedMessage(queuedID)

        // 等 deferredEnqueueTask 跑完，验证入队前拦截生效
        await viewModel.deferredEnqueueTask?.value
        #expect(viewModel.taskCoordinator.taskQueue.isEmpty(for: server.id))
        #expect(mockAI.callCount("sendMessageStreaming") == 0)
        #expect(!viewModel.messages.contains(where: { $0.id == queuedID }))
        try await waitUntil {
            let stored = (try? await store.fetchMessages(forServer: server.id)) ?? []
            return !stored.contains(where: { $0.id == queuedID })
        }
    }

    @Test("聊天里只加载了最近一页、又正好在重新读取时发出的消息：照样执行，带上完整的对话")
    func sendingDuringReload() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)
        let start = Date(timeIntervalSinceNow: -3_600)
        try await store.addMessages((0..<350).map {
            Message(role: $0 % 2 == 0 ? .user : .assistant, content: "history \($0)", timestamp: start.addingTimeInterval(Double($0)))
        }, toServer: server.id)
        let aiService = MockAIService()
        aiService.streamingResponses = [[.content("done"), .done]]
        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store, aiService: aiService)
        viewModel.sshManager.registerClientForTesting(serverID: server.id, client: NIOSSHClient())
        await viewModel.loadMessages()
        #expect(viewModel.hasOlderMessages)

        // 上一个任务正在收尾
        viewModel.isProcessing = true
        viewModel.inputText = "question"
        viewModel.sendMessage()
        await viewModel.syncAfterTaskCompletion()
        #expect(viewModel.messages.contains { $0.content == "question" })

        try await waitUntil(timeoutSeconds: 10) { viewModel.canTriggerContextBreak && viewModel.messages.last?.content == "done" }
        #expect(viewModel.messages.suffix(2).map(\.content) == ["question", "done"])
        #expect(aiService.callHistory.map { $0.history?.count } == [350])
    }

    @Test("断开服务器：正在执行的停下，排队的和刚发出的都不再执行，说过的话都还在")
    func disconnectStopsQueuedMessages() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)
        let aiService = MockAIService()
        let gate = Gate()
        aiService.streamingGate = { _ in await gate.wait() }
        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store, aiService: aiService)
        viewModel.sshManager.registerClientForTesting(serverID: server.id, client: NIOSSHClient())
        func send(_ text: String) {
            viewModel.inputText = text
            viewModel.sendMessage()
        }

        send("A")
        send("B")
        try await waitUntil {
            aiService.callCount("sendMessageStreaming") == 1 && viewModel.taskCoordinator.taskQueue.count(for: server.id) == 1
        }
        // C 还没有入队就断开
        send("C")
        await viewModel.disconnectAndCleanup()
        await viewModel.deferredEnqueueTask?.value
        await gate.open()
        try await Task.sleep(for: .milliseconds(100))

        #expect(aiService.callCount("sendMessageStreaming") == 1)
        #expect(!viewModel.taskCoordinator.hasActiveTask(for: server.id))
        #expect(viewModel.taskCoordinator.taskQueue.isEmpty(for: server.id))
        #expect(viewModel.queuedMessageIDs.isEmpty && !viewModel.isProcessing)
        #expect(viewModel.messages.filter { $0.role == .user }.map(\.content) == ["A", "B", "C"])
    }

    @Test("重新打开聊天的同时任务结束：聊天回到空闲，回答完整", arguments: 0..<5)
    func runEndsWhileReopening(delay: Int) async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)
        let aiService = MockAIService()
        aiService.streamingResponses = [[.content("answer"), .done]]
        let gate = Gate()
        aiService.streamingGate = { _ in await gate.wait() }
        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store, aiService: aiService)
        viewModel.sshManager.registerClientForTesting(serverID: server.id, client: NIOSSHClient())
        viewModel.inputText = "question"
        viewModel.sendMessage()
        try await waitUntil { aiService.callCount("sendMessageStreaming") == 1 }

        viewModel.detachObserver()
        async let opening: Void = viewModel.loadMessages()
        try await Task.sleep(for: .milliseconds(delay))
        await gate.open()
        await opening
        try await waitUntil { viewModel.canTriggerContextBreak && viewModel.messages.last?.content == "answer" }
        #expect(viewModel.messages.map(\.content) == ["question", "answer"])
        #expect(!viewModel.isStreaming)
    }

    @Test("打开着的聊天收到分组任务：显示进度和回答，还没轮到的标成排队")
    func groupPromptsInOpenChat() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)
        let aiService = MockAIService()
        aiService.streamingResponses = ["A", "B"].map { [.content("answer \($0)"), .done] }
        let gate = Gate()
        aiService.streamingGate = { _ in await gate.wait() }
        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store, aiService: aiService)
        let coordinator = viewModel.taskCoordinator
        viewModel.sshManager.registerClientForTesting(serverID: server.id, client: NIOSSHClient())
        await viewModel.loadMessages()
        func rows() -> [String] { viewModel.messages.filter { $0.role != .system }.map { $0.isLoading ? "…" : $0.content } }

        let first = Task { await coordinator.runPrompt(server: server, prompt: "A") { viewModel.showGroupPrompt($0) } }
        try await waitUntil { aiService.callCount("sendMessageStreaming") == 1 }
        let second = Task { await coordinator.runPrompt(server: server, prompt: "B") { viewModel.showGroupPrompt($0) } }
        try await waitUntil { coordinator.taskQueue.count(for: server.id) == 1 }
        #expect(rows() == ["A", "…", "B"])
        #expect(viewModel.isProcessing && viewModel.isStreaming && viewModel.queuedMessageIDs.count == 1)

        await gate.open()
        let outcomes = await [first.value, second.value]
        #expect(outcomes.map(\.assistantText) == ["answer A", "answer B"])
        try await waitUntil { viewModel.canTriggerContextBreak }
        #expect(rows() == ["A", "answer A", "B", "answer B"])
    }

    @Test("清理上下文：整段对话都用来整理记忆，包括没有加载到界面上的")
    func contextBreakLearnsFromWholeConversation() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)
        let start = Date(timeIntervalSinceNow: -1_000)
        try await store.addMessages((0..<120).map {
            Message(role: $0 % 2 == 0 ? .user : .assistant, content: "message-\($0)-", timestamp: start.addingTimeInterval(Double($0)))
        }, toServer: server.id)
        let aiService = MockAIService()
        aiService.simpleMessageResult = #"{"save": ["App runs on port 3017"], "forget": []}"#

        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store, aiService: aiService)
        await viewModel.loadMessages()
        #expect(viewModel.hasOlderMessages)
        // 第一次没有成功，点按重试
        aiService.simpleMessageError = AIServiceError.invalidResponse
        await viewModel.triggerContextBreak()
        let breakID = try #require(viewModel.messages.last?.id)
        try await waitUntil { viewModel.learningResults[breakID] == .failed }
        aiService.simpleMessageError = nil
        await viewModel.learn(beforeBreak: breakID)

        #expect(viewModel.learningResults == [breakID: .saved(1)])
        let prompt = try #require(aiService.callHistory.last?.message)
        #expect(prompt.contains("message-0-") && prompt.contains("message-119-"))
        #expect(await viewModel.memoryService.promptSection(for: server.id).contains("App runs on port 3017"))

        // 再清理一次，中间没有说过话：没有可整理的，不再请求
        let requests = aiService.callHistory.count
        await viewModel.triggerContextBreak()
        try await Task.sleep(for: .milliseconds(100))
        #expect(aiService.callHistory.count == requests)
    }

    @Test("重进页面自愈：无活动任务且队列为空时复位 stale 排队状态")
    func loadMessages_resetsStaleQueuedState_whenNoActiveTaskAndEmptyQueue() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)

        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        // 构造离屏完成后的 stale 状态：任务运行中用户离开（observer 注销）→
        // 任务完成（syncAfterTaskCompletion 永不触发）→ 标记与 isProcessing 残留
        let staleID = UUID()
        viewModel.markAsQueued(staleID)
        viewModel.isProcessing = true
        #expect(!viewModel.canTriggerContextBreak)

        // 重进页面：coordinator 无该 server 活动任务且队列为空 → 自愈
        await viewModel.loadMessages()

        #expect(viewModel.isProcessing == false)
        #expect(viewModel.queuedMessageIDs.isEmpty)
        #expect(viewModel.canTriggerContextBreak)
    }

    @Test("重进页面自愈保留等待入队消息的标记")
    func loadMessages_selfHeal_preservesPendingEnqueueMarkers() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)

        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        let staleID = UUID()
        let pendingID = UUID()
        viewModel.markAsQueued(staleID)
        viewModel.markAsQueued(pendingID)
        viewModel.pendingEnqueueMessageIDs.insert(pendingID)
        viewModel.isProcessing = true

        await viewModel.loadMessages()

        // stale 标记被清掉，等待入队的标记保留
        #expect(viewModel.isProcessing == false)
        #expect(viewModel.queuedMessageIDs == [pendingID])
    }

    @Test("重进页面有活动任务时以队列∪等待入队修剪标记")
    func loadMessages_withActiveTask_prunesMarkersToQueueUnionPending() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)

        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        let executedID = UUID()     // 已被 dequeue 执行，标记应被摘除
        let stillQueuedID = UUID()  // 仍真实排队
        let pendingID = UUID()      // 正在等待入队
        viewModel.markAsQueued(executedID)
        viewModel.markAsQueued(stillQueuedID)
        viewModel.markAsQueued(pendingID)
        viewModel.pendingEnqueueMessageIDs.insert(pendingID)
        viewModel.taskCoordinator.taskQueue.enqueue(
            QueuedTask(id: stillQueuedID, serverID: server.id, text: "still queued")
        )
        let holdTask = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        viewModel.taskCoordinator.lifecycleManager.registerTaskForTesting(serverID: server.id, task: holdTask)

        await viewModel.loadMessages()

        #expect(viewModel.isProcessing == true)
        #expect(viewModel.queuedMessageIDs == [stillQueuedID, pendingID])

        holdTask.cancel()
        viewModel.taskCoordinator.taskQueue.cancelAll(for: server.id)
    }

    @Test("排队消息执行完成后 canTriggerContextBreak 恢复")
    func canTriggerContextBreak_recoversAfterQueuedTaskExecutes() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)

        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        let mockAI = try #require(viewModel.aiService as? MockAIService)
        mockAI.streamingResponses = [
            [.content("first done"), .done],
            [.content("second done"), .done],
        ]
        viewModel.sshManager.registerClientForTesting(serverID: server.id, client: NIOSSHClient())

        // 同一 MainActor turn 内连发两条：第二条必然走排队路径（isProcessing 已为 true）
        viewModel.inputText = "first"
        viewModel.sendMessage()
        viewModel.inputText = "second"
        viewModel.sendMessage()
        #expect(viewModel.queuedMessageIDs.count == 1)
        #expect(!viewModel.canTriggerContextBreak)

        // 等待两个任务全部完成、队列排空
        try await waitUntil(timeoutSeconds: 10) {
            !viewModel.taskCoordinator.hasActiveTask(for: server.id)
                && viewModel.taskCoordinator.taskQueue.isEmpty(for: server.id)
        }

        // 排队标记被清除（observer 推送摘除或完成点交集兜底）、isProcessing 复位
        try await waitUntil {
            viewModel.canTriggerContextBreak
        }
        #expect(viewModel.queuedMessageIDs.isEmpty)
    }
}
