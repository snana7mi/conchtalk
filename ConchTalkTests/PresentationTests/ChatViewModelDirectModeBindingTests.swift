/// 文件说明：ChatViewModelDirectModeBindingTests，验证 ChatViewModel 与 DirectSessionCoordinator 的绑定行为。
import Testing
@testable import ConchTalk
import Foundation
@preconcurrency import ACPModel

@Suite("ChatViewModel DirectMode Binding")
@MainActor
struct ChatViewModelDirectModeBindingTests {

    // MARK: - directModePresentation 派生测试

    @Test("directModePresentation idle 时为 inactive")
    func directModePresentation_idleIsInactive() async throws {
        let coordinator = DirectSessionCoordinator()
        let presentation = DirectModePresentationState.build(from: coordinator.state)

        #expect(presentation.modeState == .inactive)
        #expect(!presentation.isActive)
        #expect(presentation.agent == nil)
        #expect(presentation.statusBar.status == .inactive)
        #expect(presentation.inputBar.mode == .normal)
        #expect(!presentation.isExecuting)
        #expect(presentation.transition == .none)
    }

    @Test("directModePresentation connected 时为 active")
    func directModePresentation_connectedIsActive() async throws {
        let (coordinator, _) = makeCoordinator(outcomes: [
            .success(displayName: "Codex")
        ])
        let agent = AgentInfo(type: .codex, path: "/usr/bin/codex", version: nil)
        await coordinator.connect(agent: agent, cwd: "/tmp/work")

        let presentation = DirectModePresentationState.build(from: coordinator.state)

        #expect(presentation.modeState == .active)
        #expect(presentation.isActive)
        #expect(presentation.agent == .init(name: "Codex", type: .codex))
        #expect(presentation.statusBar.status == .connected)
        #expect(presentation.statusBar.marker == .direct)
        #expect(presentation.inputBar.mode == .direct)
        #expect(presentation.inputBar.isEnabled == true)
        #expect(presentation.inputBar.showsCancel == false)
        #expect(!presentation.isExecuting)
        #expect(presentation.transition == .none)
    }

    @Test("directModePresentation executing 时 isExecuting 且 showsCancel")
    func directModePresentation_executingState() async throws {
        let (coordinator, _) = makeCoordinator(outcomes: [
            .success(displayName: "Codex", promptBehavior: .waitForDisconnect)
        ])
        let agent = AgentInfo(type: .codex, path: "/usr/bin/codex", version: nil)
        await coordinator.connect(agent: agent, cwd: "/tmp/work")

        coordinator.sendPrompt("hello")
        await Task.yield()

        let presentation = DirectModePresentationState.build(from: coordinator.state)

        #expect(presentation.isExecuting)
        #expect(presentation.statusBar.status == .executing)
        #expect(presentation.inputBar.showsCancel == true)
        #expect(presentation.inputBar.isEnabled == false)

        coordinator.cancelPrompt()
    }

    @Test("directModePresentation failed 时为 active 且 status 为 failed")
    func directModePresentation_failedState() async throws {
        let (coordinator, _) = makeCoordinator(outcomes: [
            .failure(message: "boom")
        ])
        let agent = AgentInfo(type: .codex, path: "/usr/bin/codex", version: nil)
        await coordinator.connect(agent: agent, cwd: "/tmp/work")

        let presentation = DirectModePresentationState.build(from: coordinator.state)

        #expect(presentation.modeState == .active)
        #expect(presentation.statusBar.status == .failed)
    }

    // MARK: - 事件消费测试（直接调用 handleDirectSessionEvent）

    @Test("handleDirectSessionEvent messageReady 追加消息")
    func handleEvent_messageReadyAppendsToMessages() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        let vm = ChatViewModelTestSupport.makeViewModel(server: server, store: store)

        let initialCount = vm.messages.count
        let userMsg = Message(role: .user, content: "hello", source: .directAgent(agentName: "Codex"))
        await vm.handleDirectSessionEvent(.messageReady(userMsg))

        #expect(vm.messages.count == initialCount + 1)
        #expect(vm.messages.last?.content == "hello")
        #expect(vm.messages.last?.role == .user)
    }

    @Test("handleDirectSessionEvent lifecycleChanged executing 更新 isAgentExecuting 和 isStreaming")
    func handleEvent_lifecycleExecutingUpdatesFlags() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        let vm = ChatViewModelTestSupport.makeViewModel(server: server, store: store)

        await vm.handleDirectSessionEvent(.lifecycleChanged(.executing))

        #expect(vm.isAgentExecuting)
        #expect(vm.isStreaming)

        await vm.handleDirectSessionEvent(.lifecycleChanged(.connected))

        #expect(!vm.isAgentExecuting)
        #expect(!vm.isStreaming)
    }

    @Test("handleDirectSessionEvent lifecycleChanged executing 为直连模式插入 loading 占位")
    func handleEvent_lifecycleExecutingAppendsLoadingPlaceholder() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        let vm = ChatViewModelTestSupport.makeViewModel(server: server, store: store)

        await vm.handleDirectSessionEvent(.lifecycleChanged(.executing))

        #expect(vm.messages.contains { $0.role == .assistant && $0.isLoading })
    }

    @Test("handleDirectSessionEvent assistant messageReady 会移除 loading 占位")
    func handleEvent_assistantMessageReadyRemovesLoadingPlaceholder() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        let vm = ChatViewModelTestSupport.makeViewModel(server: server, store: store)

        vm.messages.append(Message(role: .assistant, content: "", isLoading: true, source: .directAgent(agentName: "Kimi Code CLI")))

        let assistantMsg = Message(role: .assistant, content: "hello", source: .directAgent(agentName: "Kimi Code CLI"))
        await vm.handleDirectSessionEvent(.messageReady(assistantMsg))

        #expect(vm.messages.filter { $0.isLoading }.isEmpty)
        #expect(vm.messages.last?.content == "hello")
    }

    @Test("代理的一轮结束后，步骤和回复按顺序留在聊天里并保存")
    func handleEvent_turnReadyKeepsSteps() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)
        let vm = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        let source = MessageSource.directAgent(agentName: "Codex")

        await vm.handleDirectSessionEvent(.messageReady(Message(role: .user, content: "fix it", source: source)))
        await vm.handleDirectSessionEvent(.lifecycleChanged(.executing))
        let step = AgentStreamEvent.tool(AgentToolStep(id: "1", name: "Bash", status: .completed, output: "ok"))
        await vm.handleDirectSessionEvent(.streamUpdate(step))
        #expect(vm.agentStreamEvents.count == 1)

        let turn = [AgentStreamEvent.text("Looking."), step, .text("Fixed.")].messages(source: source)
        await vm.handleDirectSessionEvent(.turnReady(turn))

        #expect(vm.messages.map(\.content) == ["fix it", "Looking.", "Bash", "Fixed."])
        #expect(!vm.messages.contains { $0.isLoading })
        #expect(vm.agentStreamEvents.isEmpty)
        let saved = try await store.fetchMessages(forServer: server.id)
        #expect(saved.map(\.content) == ["fix it", "Looking.", "Bash", "Fixed."])
        #expect(saved.map(\.source) == Array(repeating: source, count: 4))
        #expect(saved[2].toolCall?.outcome?.status == .succeeded)
    }

    @Test("上一轮剩下的事件不会出现在下一轮里")
    func handleEvent_nextQuestionStartsClean() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let vm = ChatViewModelTestSupport.makeViewModel(server: TestFixtures.makeServer(), store: store)
        await vm.handleDirectSessionEvent(.streamUpdate(.text("late")))

        await vm.handleDirectSessionEvent(.messageReady(Message(role: .user, content: "next", source: .directAgent(agentName: "Codex"))))
        #expect(vm.agentStreamEvents.isEmpty)
    }

    @Test("代理执行时不能清空上下文")
    func contextBreakWaitsForTheAgent() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let vm = ChatViewModelTestSupport.makeViewModel(server: TestFixtures.makeServer(), store: store)
        #expect(vm.canTriggerContextBreak)
        await vm.handleDirectSessionEvent(.lifecycleChanged(.executing))
        #expect(!vm.canTriggerContextBreak)
        await vm.handleDirectSessionEvent(.lifecycleChanged(.connected))
        #expect(vm.canTriggerContextBreak)
    }

    @Test("关闭聊天时保存代理做到一半的这一轮")
    func closeSession_savesTheUnfinishedTurn() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)
        let vm = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        let probes = SessionProbePool()
        let (coordinator, _) = makeCoordinator(
            outcomes: [.success(displayName: "Codex", promptBehavior: .waitForDisconnect)], probes: probes
        )
        // 换上测试用的协调器后没有人消费它的事件，与断开连接时的情形一致
        vm.directSessionCoordinator = coordinator
        await coordinator.connect(agent: AgentInfo(type: .codex, path: "/usr/bin/codex", version: nil), cwd: "/w")
        coordinator.sendPrompt("go")
        try await waitUntil(timeout: .seconds(2)) { coordinator.state.lifecycle == .executing }
        for _ in 0..<200 {
            if await probes.firstSession() != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await probes.firstSession()?.emit(.toolCall(ToolCallUpdate(
            toolCallId: "1", status: .inProgress, title: "npm test", kind: .execute
        )))
        try await waitUntil(timeout: .seconds(2)) { !coordinator.state.accumulatedEvents.isEmpty }

        await vm.closeSession()

        let saved = try await store.fetchMessages(forServer: server.id)
        #expect(saved.map(\.content) == ["npm test"])
        #expect(saved.first?.toolCall?.outcome?.status == .cancelled)
        #expect(coordinator.state.lifecycle == .idle)
    }

    @Test("handleDirectSessionEvent lifecycleChanged idle 清除 processing 和 agentStreamEvents")
    func handleEvent_lifecycleIdleClearsState() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        let vm = ChatViewModelTestSupport.makeViewModel(server: server, store: store)

        vm.isProcessing = true
        vm.agentStreamEvents = [.text("delta")]

        await vm.handleDirectSessionEvent(.lifecycleChanged(.idle))

        #expect(!vm.isProcessing)
        #expect(vm.agentStreamEvents.isEmpty)
        #expect(!vm.isAgentExecuting)
        #expect(!vm.isStreaming)
    }

    @Test("handleDirectSessionEvent error 追加系统消息")
    func handleEvent_errorAppendsSystemMessage() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        let vm = ChatViewModelTestSupport.makeViewModel(server: server, store: store)

        await vm.handleDirectSessionEvent(.error("connection refused"))

        let errorMessages = vm.messages.filter { $0.systemMessageType == .error }
        #expect(!errorMessages.isEmpty)
        #expect(errorMessages.first?.content.contains("connection refused") == true)
    }

    @Test("handleDirectSessionEvent streamUpdate 追加到 agentStreamEvents")
    func handleEvent_streamUpdateAppendsEvents() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        let vm = ChatViewModelTestSupport.makeViewModel(server: server, store: store)

        let initialTrigger = vm.streamingScrollTrigger
        await vm.handleDirectSessionEvent(.streamUpdate(.text("hello")))
        try await waitUntil(timeout: .milliseconds(500)) {
            vm.streamingScrollTrigger > initialTrigger
        }

        #expect(vm.agentStreamEvents.count == 1)
        #expect(vm.streamingScrollTrigger > initialTrigger)
    }

    @Test("handleDirectSessionEvent contextSummaryReady 追加 aiContext 消息")
    func handleEvent_contextSummaryAppendsAIContext() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        let vm = ChatViewModelTestSupport.makeViewModel(server: server, store: store)

        await vm.handleDirectSessionEvent(.contextSummaryReady("[Context] Direct session summary"))

        let aiContextMessages = vm.messages.filter { $0.systemMessageType == .aiContext }
        #expect(!aiContextMessages.isEmpty)
        #expect(aiContextMessages.last?.content == "[Context] Direct session summary")
    }

    @Test("permissionRequested 事件设置 directPermissionRequest 状态")
    func handlePermissionRequestedEvent() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let vm = ChatViewModelTestSupport.makeViewModel(
            server: TestFixtures.makeServer(), store: store)

        let request = ACPPermissionRequest(
            description: "Run npm install", tool: "execute", options: [])
        await vm.handleDirectSessionEvent(.permissionRequested(request))

        #expect(vm.directPermissionRequest?.description == "Run npm install")
    }

    @Test("lifecycle idle 时清空 directPermissionRequest")
    func lifecycleIdleClearsDirectPermissionRequest() async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let vm = ChatViewModelTestSupport.makeViewModel(
            server: TestFixtures.makeServer(), store: store)

        let request = ACPPermissionRequest(
            description: "Pending edit", tool: "edit", options: [])
        await vm.handleDirectSessionEvent(.permissionRequested(request))
        #expect(vm.directPermissionRequest != nil)

        await vm.handleDirectSessionEvent(.lifecycleChanged(.idle))
        #expect(vm.directPermissionRequest == nil)
    }

    // MARK: - 辅助

    private func makeCoordinator(
        outcomes: [SessionFactoryOutcome],
        probes: SessionProbePool = SessionProbePool()
    ) -> (DirectSessionCoordinator, SessionProbePool) {
        let pool = probes
        let factory: DirectSessionCoordinator.SessionFactory = makeCoordinatorSessionFactory(outcomes, probes: pool)
        let coordinator = DirectSessionCoordinator(sessionFactory: factory)
        return (coordinator, pool)
    }

    private func waitUntil(timeout: Duration, condition: @MainActor @escaping () -> Bool) async throws {
        let start = ContinuousClock.now
        while !condition() {
            if ContinuousClock.now - start > timeout {
                Issue.record("Condition did not become true before timeout")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
