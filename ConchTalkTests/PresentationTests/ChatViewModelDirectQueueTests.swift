/// 文件说明：ChatViewModelDirectQueueTests，验证直连代理还在工作时发出的消息：排队、轮到时发送、撤回，以及会话先结束时收回。
import Testing
@testable import ConchTalk
import Foundation
import SwiftUI
@preconcurrency import ACPModel

@Suite("直连模式里排队的消息", .timeLimit(.minutes(1)))
@MainActor
struct ChatViewModelDirectQueueTests {
    private let store: SwiftDataStore
    private let server = TestFixtures.makeServer()
    private let aiService = MockAIService()
    private let probes = SessionProbePool()
    private let codex = AgentInfo(type: .codex, path: "/usr/bin/codex", version: nil)
    private let coordinator: DirectSessionCoordinator
    private let viewModel: ChatViewModel

    /// 每个测试开始时已经在和 Codex 直接对话。它的每一轮都等到 `answer` 才结束。
    init() async throws {
        store = try ChatViewModelTestSupport.makeInMemoryStore()
        try await store.saveServer(server)
        coordinator = DirectSessionCoordinator(sessionFactory: makeCoordinatorSessionFactory([
            .success(displayName: "Codex", promptBehavior: .waitForDisconnect),
            .success(displayName: "Codex", promptBehavior: .waitForDisconnect),
        ], probes: probes))
        viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store, aiService: aiService)
        viewModel.directSessionCoordinator = coordinator
        viewModel.directEventTask?.cancel()
        viewModel.startDirectSessionEventConsumption()
        await coordinator.connect(agent: codex)
    }

    // MARK: - 排队和发送

    @Test("代理工作时发的消息立刻显示为排队，之后按顺序各成一轮")
    func queuedMessagesTakeTurnsInOrder() async throws {
        send("A", "B", "C")
        #expect(queued == ["B", "C"])
        #expect(viewModel.inputText.isEmpty)
        let bubble = viewModel.messages.first { $0.content == "B" }?.id
        try await expectRows(["A", "…", "B", "C"])

        try await answer("answer A")
        try await expectRows(["A", "answer A", "B", "…", "C"])
        #expect(queued == ["C"])
        #expect(viewModel.messages.first { $0.content == "B" }?.id == bubble)

        try await answer("answer B")
        try await expectRows(["A", "answer A", "B", "answer B", "C", "…"])
        #expect(queued.isEmpty)

        try await answer("answer C")
        try await expectRows(["A", "answer A", "B", "answer B", "C", "answer C"])
        try await expectSaved(["A", "answer A", "B", "answer B", "C", "answer C"])
        #expect(try await session().receivedPrompts == ["A", "B", "C"])
        #expect(viewModel.canTriggerContextBreak)
    }

    @Test("离开聊天再回来，排队的消息还在，先后不变")
    func queueSurvivesReopeningTheChat() async throws {
        send("A", "B", "C")
        try await expectRows(["A", "…", "B", "C"])
        await reopenChat()
        #expect(rows == ["A", "…", "B", "C"])
        #expect(queued == ["B", "C"])

        try await answer("answer A")
        try await expectRows(["A", "answer A", "B", "…", "C"])
        await reopenChat()
        #expect(rows == ["A", "answer A", "B", "…", "C"])
        #expect(queued == ["C"])

        // 页面关着的时候也接着发
        viewModel.detachObserver()
        try await answer("answer B")
        try await answer("answer C")
        let finished = ["A", "answer A", "B", "answer B", "C", "answer C"]
        try await expectSaved(finished)

        // 重新打开 App，从数据库读到的先后也一样
        let reopened = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        await reopened.loadMessages()
        #expect(reopened.messages.map(\.content) == finished)
    }

    @Test("两轮之间：新消息不插队，上一轮的回答排在等着的消息前面")
    func messagesKeepTheirPlaceBetweenTurns() async throws {
        let coordinator = DirectSessionCoordinator(sessionFactory: makeCoordinatorSessionFactory(
            [.success(displayName: "Codex")], probes: SessionProbePool()
        ))
        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        viewModel.directSessionCoordinator = coordinator
        viewModel.directEventTask?.cancel()
        /// 由测试自己处理事件，可以停在任何一步。
        func handleEvents(until isLast: (DirectSessionEvent) -> Bool) async {
            for await event in coordinator.events {
                await viewModel.handleDirectSessionEvent(event)
                if isLast(event) { return }
            }
        }
        await coordinator.connect(agent: codex)
        await handleEvents { if case .metadataUpdated = $0 { true } else { false } }

        // 代理已经答完 A，界面还不知道
        send("A", "B", to: viewModel)
        try await waitUntil { coordinator.state.lifecycle == .connected }
        send("C", to: viewModel)
        #expect(viewModel.messages.map(\.content) == ["B", "C"])

        await handleEvents { if case .turnReady = $0 { true } else { false } }
        #expect(viewModel.messages.map(\.content) == ["A", "reply", "B", "C"])

        viewModel.startDirectSessionEventConsumption()
        try await expectSaved(["A", "reply", "B", "reply", "C", "reply"])
    }

    @Test("上一轮报错、代理还连着时，排队的消息照常发出")
    func queueGoesOnAfterAnError() async throws {
        send("A", "B")
        try await answer("half of A", error: TestSessionError(message: "boom"))
        try await expectRows(["A", "half of A", "Error: boom", "B", "…"])

        try await answer("answer B")
        try await expectSaved(["A", "half of A", "Error: boom", "B", "answer B"])
    }

    @Test("同时进行的普通任务结束时，等着代理的消息还在排队")
    func finishedNormalTaskKeepsTheQueue() async throws {
        send("A", "B")
        try await expectRows(["A", "…", "B"])
        await viewModel.syncAfterTaskCompletion()
        #expect(queued == ["B"])

        try await answer("answer A")
        try await expectRows(["A", "answer A", "B", "…"])
    }

    @Test("真实的连接代码也一样：连发三条，每条各成一轮", arguments: [AgentType.claude, .codex, .opencode])
    func queueWorksOverSSH(type: AgentType) async throws {
        let fixture = try await LoopbackSSHFixture(agent: StandInAgent(type: type, answer: ["checked"]).reply)
        try await fixture.connectAccepting()
        let client = try #require(await fixture.manager.getClient(for: fixture.server.id)?.citadelClient)
        let viewModel = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        // 测试服务端会在本机真的执行 App 发来的命令，路径必须是任何进程都不会用到的
        let agent = AgentInfo(type: type, path: "/conchtalk-test/\(UUID().uuidString)/agent", version: nil)
        await viewModel.directSessionCoordinator.connect(agent: agent, cwd: "/tmp", sshClient: client)
        try #require(viewModel.directSessionCoordinator.state.lifecycle == .connected)

        send("A", "B", "C", to: viewModel)
        try await expectSaved(["A", "checked", "B", "checked", "C", "checked"])
        #expect(viewModel.messages.map(\.content) == ["A", "checked", "B", "checked", "C", "checked"])
        await fixture.tearDown()
    }

    // MARK: - 撤回

    @Test("撤回的消息不再发给代理，也不保存；已经发出的不能撤回")
    func recalledMessageIsNeverSent() async throws {
        send("A", "B", "C")
        try await expectRows(["A", "…", "B", "C"])
        viewModel.recallQueuedMessage(try #require(viewModel.messages.first { $0.content == "B" }).id)
        #expect(rows == ["A", "…", "C"])

        try await answer("answer A")
        try await expectRows(["A", "answer A", "C", "…"])
        viewModel.recallQueuedMessage(try #require(viewModel.messages.first { $0.content == "C" }).id)
        try await answer("answer C")
        try await expectRows(["A", "answer A", "C", "answer C"])
        try await expectSaved(["A", "answer A", "C", "answer C"])
        #expect(try await session().receivedPrompts == ["A", "C"])
    }

    // MARK: - 会话先结束

    enum Ending: CaseIterable {
        case leaving, closing, lostConnection, agentExit, contextCleared, otherAgent
    }

    @Test("会话先结束时，没发出的文字回到输入框，不会交给别的会话或普通 AI", arguments: Ending.allCases)
    func unsentTextReturnsToTheInput(ending: Ending) async throws {
        send("A", "second question", "third question")
        viewModel.inputText = "draft"
        try await expectRows(["A", "…", "second question", "third question"])
        let first = try await session()
        try await waitUntil { await first.isPrompting }

        switch ending {
        case .leaving: await viewModel.leaveDirectMode()
        case .closing: await viewModel.closeSession()
        case .lostConnection: await first.loseConnection()
        case .agentExit: await first.finishPrompt(error: ACPConnectionError.disconnected)
        case .contextCleared: await coordinator.rotateAfterContextBreak()
        case .otherAgent: await coordinator.connect(agent: AgentInfo(type: .claude, path: "/usr/bin/claude", version: nil))
        }

        try await waitUntil { viewModel.inputText == "second question\nthird question\ndraft" }
        #expect(viewModel.queuedMessageIDs.isEmpty)
        #expect(!rows.contains { $0.contains("question") })

        if ending == .contextCleared || ending == .otherAgent {
            // 新的会话只收到之后发的
            send("next")
            let second = try await session(1)
            try await waitUntil { await second.isPrompting }
            #expect(await second.receivedPrompts == ["next"])
        } else {
            try await waitUntil { coordinator.state.lifecycle == .idle }
        }
        #expect(try await saved().allSatisfy { !$0.contains("question") })
        #expect(await first.receivedPrompts == ["A"])
        #expect(aiService.callCount("sendMessageStreaming") == 0)
        await first.finishPrompt()
    }

    @Test("主动结束会话时，留给普通 AI 的摘要里没有没发出的消息", arguments: [Ending.leaving, .closing])
    func summaryLeavesOutUnsentMessages(ending: Ending) async throws {
        send("A", "second question")
        try await expectRows(["A", "…", "second question"])
        if ending == .leaving { await viewModel.leaveDirectMode() } else { await viewModel.closeSession() }

        try await waitUntil { try await saved().contains { $0.contains("Direct session with Codex:\n- User: A") } }
        #expect(try await saved().allSatisfy { !$0.contains("second question") })
        #expect(viewModel.inputText == "second question")
    }

    // MARK: - 附件

    private let file = FileAttachment(fileName: "a.log", fileSize: 3, mimeType: "text/plain", data: Data("abc".utf8))

    @Test("发给代理时附件留在输入栏里，不会悄悄丢掉")
    func attachmentsStayInTheInputBar() async throws {
        viewModel.attachments = [file]
        viewModel.sendMessage()
        #expect(viewModel.messages.isEmpty)
        #expect(viewModel.attachments.map(\.fileName) == ["a.log"])

        send("A")
        try await expectRows(["A", "…"])
        #expect(viewModel.attachments.map(\.fileName) == ["a.log"])
    }

    @Test("只有附件时，发给代理的发送按钮不可用")
    func sendButtonNeedsTextForAnAgent() {
        func canSend(_ text: String, canSendAttachments: Bool) -> Bool {
            ChatInputBar(
                text: .constant(text), isConnected: true, attachments: [file],
                onSend: {}, onPickFile: {}, onRemoveAttachment: { _ in },
                canSendAttachments: canSendAttachments
            ).canSend
        }
        #expect(canSend("", canSendAttachments: true))
        #expect(!canSend("", canSendAttachments: false))
        #expect(canSend("look at this", canSendAttachments: false))
    }

    // MARK: - 辅助

    private struct WaitTimeoutError: Error {}

    /// 界面上的消息，进行中的回复记作 "…"。
    private var rows: [String] { viewModel.messages.map { $0.isLoading ? "…" : $0.content } }

    /// 显示为排队的消息。
    private var queued: [String] {
        viewModel.messages.filter { viewModel.queuedMessageIDs.contains($0.id) }.map(\.content)
    }

    private func saved() async throws -> [String] {
        try await store.fetchMessages(forServer: server.id).map(\.content)
    }

    /// 不等代理，一条接一条地发。
    private func send(_ texts: String..., to other: ChatViewModel? = nil) {
        let viewModel = other ?? viewModel
        for text in texts {
            viewModel.inputText = text
            viewModel.sendMessage()
        }
    }

    /// 代理说完 `text`，结束正在做的这一轮，或者以 `error` 结束。
    private func answer(_ text: String, error: Error? = nil) async throws {
        let session = try await session()
        try await waitUntil { await session.isPrompting }
        await session.emit(.agentMessageChunk(.text(TextContent(text: text))))
        await session.finishPrompt(error: error)
    }

    /// 第 `index` 个会话。工厂在后台登记它们，要等一下。
    private func session(_ index: Int = 0) async throws -> FakeDirectAgentSession {
        try await waitUntil { await probes.sessions.count > index }
        return await probes.sessions[index]
    }

    private func reopenChat() async {
        viewModel.detachObserver()
        await viewModel.loadMessages()
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<500 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw WaitTimeoutError()
    }

    /// 等界面变成 `expected`。等不到时报出实际的内容。
    private func expectRows(_ expected: [String], sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try? await waitUntil { rows == expected }
        try #require(rows == expected, sourceLocation: sourceLocation)
    }

    /// 等保存下来的历史变成 `expected`。
    private func expectSaved(_ expected: [String], sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try? await waitUntil { try await saved() == expected }
        let saved = try await saved()
        try #require(saved == expected, sourceLocation: sourceLocation)
    }
}
