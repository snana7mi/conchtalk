/// 文件说明：AgentTaskHarness，集成测试共用的任务执行环境。
@testable import ConchTalk
import Foundation
import SwiftData
import Testing

/// AgentTaskHarness：
/// 和 App 一样组装 TaskExecutionCoordinator，用真实的提示词、工具、审批、记忆与 SSH 连接执行指令。
/// 每次运行的完整过程作为附件保存，便于查看模型的做法。
@MainActor
final class AgentTaskHarness {
    let server: Server
    let sshManager = SSHSessionManager(hostKeyPrompter: TrustingHostKeyPrompter())
    let coordinator: TaskExecutionCoordinator
    let store: SwiftDataStore
    let memory: MemoryService
    /// 测试自己用的连接，不受被测连接断开的影响。
    let probe: NIOSSHClient
    let directory = "/tmp/conchtalk-task-\(UUID().uuidString.prefix(8))"
    private(set) var approvals: [ConfirmationRequest] = []
    private let approve: (ConfirmationRequest) -> CommandApproval

    init(_ config: IntegrationTestConfig, approve: @escaping (ConfirmationRequest) -> CommandApproval) async throws {
        self.approve = approve
        let schema = Schema([
            ServerModel.self, MessageModel.self, ServerGroupModel.self, SSHKeyModel.self,
            MemoryModel.self, MemoryEntryModel.self, SystemProfileModel.self, ApprovalRuleModel.self,
        ])
        store = SwiftDataStore(modelContainer: try ModelContainer(
            for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        ))
        server = config.makeServer()
        try await store.saveServer(server)
        sshManager.store = store

        let keychain = MockKeychainService()
        let skills = SkillRegistry(preloaded: SkillRegistry.loadSkillsFromBundle())
        let subagents = SubagentRegistry(preloaded: SubagentRegistry.loadSubagentsFromBundle())
        let registry = ToolRegistryFactory.makeBaseRegistry(
            skillRegistry: skills, keychainService: keychain, subagentSummaries: subagents.subagentSummaries
        )
        let (aiService, _) = config.makeAIService(toolRegistry: registry, skillRegistry: skills, keychainService: keychain)
        memory = MemoryService(store: store, aiService: aiService)
        coordinator = TaskExecutionCoordinator(
            taskQueue: PerServerTaskQueue(),
            stateStore: TaskStreamingStateStore(),
            lifecycleManager: TaskLifecycleManager(),
            messageRepository: ChatMessageRepository(store: store),
            contextFactory: TaskExecutionContextFactory(
                sshManager: sshManager, toolRegistry: registry, memoryService: memory, store: store
            ),
            aiService: aiService,
            contextCompactor: ContextCompactor(aiService: aiService, memoryService: memory),
            keepAlive: BackgroundKeepAlive(),
            notificationService: NotificationService(),
            subagentRegistry: subagents
        )
        probe = try await config.connectSSH()
        _ = try await probe.execute(command: "mkdir -p \(directory)")
        try await sshManager.ensureConnected(to: server, password: config.password, keychainService: keychain)
    }

    /// 建好环境执行 `body`，不管成不成功都清理干净。
    static func use(
        approve: @escaping (ConfirmationRequest) -> CommandApproval = { _ in .approvedOnce },
        _ body: (AgentTaskHarness) async throws -> Void
    ) async throws {
        let harness = try await AgentTaskHarness(try #require(IntegrationTestConfig.load()), approve: approve)
        do {
            try await body(harness)
        } catch {
            await harness.tearDown()
            throw error
        }
        await harness.tearDown()
    }

    /// 自动回答审批。任务结束时观察者会被移除，所以和聊天页面一样，每条指令都重新登记。
    private func answerApprovals() {
        let serverID = server.id
        coordinator.setObserver(for: serverID, emitCurrent: false) { [unowned self] state in
            guard let request = state.pendingConfirmationRequest, request.toolCall.id != approvals.last?.toolCall.id else { return }
            approvals.append(request)
            let answer = approve(request)
            Task { @MainActor [coordinator] in coordinator.resolveToolCall(for: serverID, outcome: answer) }
        }
    }

    /// 跑完一条指令，返回这次运行产生的消息。
    func run(_ prompt: String, title: String = #function) async throws -> (outcome: ServerPromptOutcome, steps: [Message], all: [Message]) {
        let earlier = try await store.fetchMessages(forServer: server.id)
        answerApprovals()
        let outcome = await coordinator.runPrompt(server: server, prompt: prompt, history: earlier)
        let known = Set(earlier.map(\.id))
        let messages = try await store.fetchMessages(forServer: server.id).filter { !known.contains($0.id) }
        Attachment.record(Self.transcript(messages, outcome: outcome), named: "\(title).txt")
        return (outcome, messages.filter { $0.toolCall != nil }, messages)
    }

    /// 和下拉清理上下文一样：整理记忆，再插入断点。
    /// - Parameter waits: 为 false 时不等整理完就返回，模拟用户马上接着问。
    func clearContext(waits: Bool = true) async throws {
        let conversation = ExecuteNaturalLanguageCommandUseCase.currentContext(in: try await store.fetchMessages(forServer: server.id))
        let learning = Task { [memory, server] in await memory.learn(from: conversation, for: server.id) }
        try await ChatMessageRepository(store: store).appendContextBreak(toServer: server.id)
        if waits { _ = await learning.value }
    }

    /// 现在记住的内容，按时间从旧到新。
    func facts() async throws -> [MemoryEntry] {
        try await memory.facts(for: server.id)
    }

    func shell(_ command: String) async throws -> String {
        try await probe.execute(command: command).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 在测试目录里放一个可执行脚本。
    func writeScript(_ name: String, _ body: String) async throws {
        _ = try await probe.execute(command: "cat > \(directory)/\(name) <<'CT_SCRIPT'\n#!/bin/sh\n\(body)\nCT_SCRIPT\nchmod +x \(directory)/\(name)")
    }

    func tearDown() async {
        _ = try? await probe.execute(command: "rm -rf \(directory)")
        await probe.disconnect()
        await sshManager.disconnectAll()
        IntegrationTestConfig.cleanupAISettings()
        UserDefaults.standard.removeObject(forKey: "aiMaxContextTokensK")
    }

    private static func transcript(_ messages: [Message], outcome: ServerPromptOutcome) -> String {
        messages.map { message in
            guard let call = message.toolCall else {
                return "[\(message.role.rawValue)\(message.systemMessageType.map { " \($0)" } ?? "")] \(message.content)"
            }
            let arguments = String(decoding: call.argumentsJSON, as: UTF8.self)
            return "[tool \(call.toolName)] \(arguments)\n=> \(ToolResultText.text(for: message).prefix(1_500))"
        }.joined(separator: "\n\n") + "\n\noutcome: succeeded=\(outcome.succeeded) error=\(outcome.errorSummary ?? "-")"
    }
}
