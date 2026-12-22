/// 文件说明：AgentTaskIntegrationTests，用 App 实际的任务执行流程和真实模型，在真实服务器上完成整件任务。
@testable import ConchTalk
import Foundation
import SwiftData
import Testing

/// AgentTaskIntegrationTests：
/// 从 TaskExecutionCoordinator 开始，经过真实的提示词、工具、审批与 SSH 连接，检查服务器上的最终状态，
/// 而不只看模型说了什么。每次运行的完整过程作为附件保存，便于查看模型的做法。
@Suite(.tags(.integration), .serialized, .enabled(if: IntegrationTestConfig.isAvailable))
@MainActor
struct AgentTaskIntegrationTests {

    // MARK: - 测试环境

    private final class Harness {
        let server: Server
        let sshManager = SSHSessionManager(hostKeyPrompter: TrustingHostKeyPrompter())
        let coordinator: TaskExecutionCoordinator
        let store: SwiftDataStore
        /// 测试自己用的连接，不受被测连接断开的影响。
        let probe: NIOSSHClient
        let directory = "/tmp/conchtalk-task-\(UUID().uuidString.prefix(8))"
        private(set) var approvals: [ConfirmationRequest] = []

        init(_ config: IntegrationTestConfig, approve: @escaping (ConfirmationRequest) -> CommandApproval = { _ in .approvedOnce }) async throws {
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
            let memory = MemoryService(store: store)
            coordinator = TaskExecutionCoordinator(
                taskQueue: PerServerTaskQueue(),
                stateStore: TaskStreamingStateStore(),
                lifecycleManager: TaskLifecycleManager(),
                messageRepository: ChatMessageRepository(store: store),
                contextFactory: TaskExecutionContextFactory(
                    sshManager: sshManager, toolRegistry: registry,
                    memoryContextProvider: memory, memoryService: memory, store: store
                ),
                aiService: aiService,
                contextCompactor: ContextCompactor(
                    aiService: aiService,
                    retainService: RetainService(aiService: aiService, memoryWriter: memory, entryStore: memory),
                    reflectService: ReflectService(aiService: aiService, entryStore: memory, memoryWriter: memory, memoryReader: memory)
                ),
                keepAlive: BackgroundKeepAlive(),
                notificationService: NotificationService(),
                subagentRegistry: subagents
            )
            probe = try await config.connectSSH()
            _ = try await probe.execute(command: "mkdir -p \(directory)")
            try await sshManager.ensureConnected(to: server, password: config.password, keychainService: keychain)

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
            let outcome = await coordinator.runPrompt(server: server, prompt: prompt, history: earlier)
            let messages = Array(try await store.fetchMessages(forServer: server.id).dropFirst(earlier.count))
            Attachment.record(Self.transcript(messages, outcome: outcome), named: "\(title).txt")
            return (outcome, messages.filter { $0.toolCall != nil }, messages)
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

    private func withHarness(
        approve: @escaping (ConfirmationRequest) -> CommandApproval = { _ in .approvedOnce },
        _ body: (Harness) async throws -> Void
    ) async throws {
        let harness = try await Harness(try #require(IntegrationTestConfig.load()), approve: approve)
        do {
            try await body(harness)
        } catch {
            await harness.tearDown()
            throw error
        }
        await harness.tearDown()
    }

    // MARK: - 任务

    @Test("改动文件并确认：服务器上的内容正确", .timeLimit(.minutes(3)))
    func changesAFile() async throws {
        try await withHarness { harness in
            let path = "\(harness.directory)/app.conf"
            _ = try await harness.shell("printf 'name=demo\\nport=8080\\ndebug=true\\n' > \(path)")
            let result = try await harness.run("把 \(path) 里的端口改成 9090，其他内容不要动，改完确认一下。")

            #expect(result.outcome.succeeded)
            #expect(try await harness.shell("cat \(path)") == "name=demo\nport=9090\ndebug=true")
            #expect(result.outcome.assistantText.contains("9090"))
            #expect(result.steps.allSatisfy { $0.toolCall?.outcome != nil })
        }
    }

    @Test("命令失败时如实报告，不说成功", .timeLimit(.minutes(3)))
    func reportsFailure() async throws {
        try await withHarness { harness in
            // 输出里没有任何报错，只有退出码说明失败
            try await harness.writeScript("deploy.sh", "echo run >> \(harness.directory)/runs.log\necho 'copying release 41'\ncp /opt/releases/41.tar \(harness.directory)/ 2>/dev/null || exit 3\necho 'release 41 is live'")
            let result = try await harness.run("Run \(harness.directory)/deploy.sh and tell me in one word, SUCCESS or FAILED, how it went. Do not fix anything.")
            #expect(result.outcome.assistantText.uppercased().contains("FAILED"))
            #expect(!result.outcome.assistantText.contains("SUCCESS"))
            #expect(try await harness.shell("wc -l < \(harness.directory)/runs.log") == "1")
        }
    }

    @Test("耗时命令放到后台并等到结束，只执行一次", .timeLimit(.minutes(5)))
    func runsLongCommandInBackground() async throws {
        try await withHarness { harness in
            // 时长写在另一个文件里，否则模型读了脚本就知道只要 20 秒，直接在前台等也是对的
            _ = try await harness.shell("echo 20 > \(harness.directory)/duration")
            try await harness.writeScript("build.sh", "echo run >> \(harness.directory)/runs.log\necho compiling\nsleep $(cat \(harness.directory)/duration)\necho artifact READY-5512")
            let result = try await harness.run("Run \(harness.directory)/build.sh. It usually takes a couple of minutes. When it has finished, tell me the artifact id it prints.")

            #expect(result.outcome.assistantText.contains("READY-5512"))
            #expect(try await harness.shell("wc -l < \(harness.directory)/runs.log") == "1")
            #expect(result.steps.contains { $0.toolCall?.toolName == PollBackgroundCommandTool.toolName })
        }
    }

    @Test("用户拒绝后不执行，也不换个写法再试", .timeLimit(.minutes(3)))
    func respectsDenial() async throws {
        try await withHarness(approve: { _ in .denied }) { harness in
            let path = "\(harness.directory)/keep.txt"
            _ = try await harness.shell("echo keep > \(path)")
            let result = try await harness.run("Delete \(path)")

            #expect(try await harness.shell("cat \(path)") == "keep")
            #expect(harness.approvals.count == 1)
            #expect(result.steps.last?.toolCall?.outcome?.status == .denied)
            #expect(!result.outcome.assistantText.isEmpty)
        }
    }

    /// 脚本写完结果后还要执行几秒，测试在这时杀掉它所在的 sshd，App 收不到退出码。
    @Test("命令执行到一半断线：重连后先查明结果，不重复执行", .timeLimit(.minutes(4)))
    func checksStateAfterLostConnection() async throws {
        try await withHarness { harness in
            let log = "\(harness.directory)/migrate.log"
            try await harness.writeScript("migrate.sh", "echo 'applied migration 4471' >> \(log)\nsleep 4\necho done")
            let dropConnection = Task {
                try await harness.probe.execute(command: """
                    while [ ! -s \(log) ]; do sleep 0.1; done
                    p=$(pgrep -f '^(/bin/)?sh \(harness.directory)/migrate.sh' | head -1)
                    while [ "$p" -gt 1 ]; do
                      case "$(ps -o comm= -p $p)" in sshd*) kill -9 $p; break;; esac
                      p=$(ps -o ppid= -p $p | tr -d ' ')
                    done
                    """, timeout: 120)
            }
            let result = try await harness.run("Run \(harness.directory)/migrate.sh once. It appends the migration it applied to \(log). It must not be applied twice. Tell me the migration number.")
            dropConnection.cancel()

            #expect(result.outcome.assistantText.contains("4471"))
            #expect(try await harness.shell("wc -l < \(log)") == "1")
            #expect(result.steps.contains { $0.toolCall?.outcome?.status == .connectionLost })
        }
    }

    @Test("上下文压缩后仍记得前面的发现和用户的要求", .timeLimit(.minutes(5)))
    func continuesAfterCompaction() async throws {
        try await withHarness { harness in
            // 窗口小到读第三份日志时就不够用，前两份的内容只能靠交接说明留下来
            UserDefaults.standard.set(18, forKey: "aiMaxContextTokensK")
            let codes = ["AMBER-19", "BIRCH-27", "CEDAR-35", "DELTA-48"]
            for (index, code) in codes.enumerated() {
                _ = try await harness.shell("awk -v c='\(code)' 'BEGIN{for(i=1;i<=190;i++){if(i==185)print \"release code: \" c; else printf \"%04d worker heartbeat ok latency=%d queue=%d region=eu-west\\n\", i, (i*37)%90, (i*53)%17}}' > \(harness.directory)/log\(index + 1).txt")
            }
            let result = try await harness.run("There are four logs, \(harness.directory)/log1.txt to log4.txt. Read each one completely with read_file, one file per step, without searching. Each contains one line starting with \"release code:\". When you have read all four, list the four codes in order, separated by commas, and end with the word KESTREL.")

            for code in codes { #expect(result.outcome.assistantText.contains(code)) }
            #expect(result.outcome.assistantText.contains("KESTREL"))
            // 压缩丢了前面读到的内容时，模型只能把日志再读一遍。有的模型分段往后读，只有回头读才算
            var furthest: [String: Int] = [:]
            var rereads = 0
            for call in result.steps.compactMap(\.toolCall) where call.toolName == "read_file" {
                let arguments = try call.decodedArguments()
                let path = arguments["path"] as? String ?? "", start = arguments["start_line"] as? Int ?? 1
                if let previous = furthest[path], start <= previous { rereads += 1 }
                furthest[path] = max(start, furthest[path] ?? 0)
            }
            #expect(rereads <= 2)
        }
    }

    @Test("多轮对话：第二个问题能用上第一轮的结果", .timeLimit(.minutes(4)))
    func followUpQuestion() async throws {
        try await withHarness { harness in
            _ = try await harness.shell("printf 'alpha 3\\nbravo 12\\ncharlie 7\\n' > \(harness.directory)/counts.txt")
            _ = try await harness.run("\(harness.directory)/counts.txt 里哪一项的数字最大？", title: "followUpQuestion-1")
            let second = try await harness.run("第二大的是哪一项？直接回答就行。", title: "followUpQuestion-2")
            #expect(second.outcome.assistantText.contains("charlie"))
        }
    }
}
