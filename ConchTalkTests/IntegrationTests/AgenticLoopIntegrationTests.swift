/// 文件说明：AgenticLoopIntegrationTests，端到端 AI → Tool → AI 循环的集成测试。
@testable import ConchTalk
import Foundation
import Testing

/// AgenticLoopIntegrationTests：
/// 验证 AI 发起工具调用、执行工具、将结果回传 AI 的完整 agentic loop，
/// 以及工具安全分级的正确性。
@Suite(.tags(.integration), .serialized, .enabled(if: IntegrationTestConfig.isAvailable))
struct AgenticLoopIntegrationTests {

    // MARK: - 生产主循环

    /// 用 App 实际使用的主循环跑一次指令，返回最终回复与执行过的工具调用消息。
    private func run(
        _ message: String,
        history: [Message] = [],
        config: IntegrationTestConfig,
        sshClient: SSHClientProtocol,
        permissionLevel: PermissionLevel = .standard
    ) async throws -> (finalText: String, commands: [Message], all: [Message]) {
        let toolRegistry = ToolRegistry(tools: [
            ExecuteSSHCommandTool(),
            ReadFileTool(),
            WriteFileTool(),
        ])
        let (service, _) = config.makeAIService(toolRegistry: toolRegistry)
        let useCase = ExecuteNaturalLanguageCommandUseCase(
            aiService: service,
            sshClient: sshClient,
            toolRegistry: toolRegistry,
            serverID: UUID(),
            permissionLevel: permissionLevel,
            maxIterations: 12
        )
        let messages = try await useCase.execute(
            userMessage: message,
            conversationHistory: history,
            serverContext: "Integration test server"
        )
        let finalText = messages.last(where: { $0.role == .assistant })?.content ?? ""
        return (finalText, messages.filter { $0.role == .command }, messages)
    }

    // MARK: - 工具调用后仍记得用户的问题

    /// 口令只出现在用户的问题里。工具执行完后模型如果看不到原问题，就答不出来。
    @Test("工具执行后，模型仍按用户的原问题回答", .timeLimit(.minutes(2)))
    func answersTheOriginalQuestionAfterToolCall() async throws {
        let config = try #require(IntegrationTestConfig.load())
        defer { IntegrationTestConfig.cleanupAISettings() }
        let sshClient = try await config.connectSSH()
        defer { Task { await sshClient.disconnect() } }

        let hostname = try await sshClient.execute(command: "cat /etc/hostname")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let result = try await run(
            "Use a tool to read /etc/hostname. Then reply with exactly one line: the hostname, a space, and the code word PINEAPPLE-7421.",
            config: config,
            sshClient: sshClient
        )

        #expect(!result.commands.isEmpty, "应至少调用一次工具")
        #expect(result.finalText.contains(hostname), "回复里应有主机名：\(result.finalText)")
        #expect(result.finalText.contains("PINEAPPLE-7421"), "回复里应有用户给的口令：\(result.finalText)")
    }

    // MARK: - 多步任务

    /// 两步都要做完，并且第二步依赖第一步的结果。
    @Test("能连续执行多步，并在最后按要求汇总", .timeLimit(.minutes(3)))
    func completesDependentSteps() async throws {
        let config = try #require(IntegrationTestConfig.load())
        defer { IntegrationTestConfig.cleanupAISettings() }
        let sshClient = try await config.connectSSH()
        defer { Task { await sshClient.disconnect() } }

        let dir = "/tmp/conchtalk-loop-\(UUID().uuidString.prefix(8))"
        _ = try await sshClient.execute(command: "mkdir -p \(dir) && echo \(dir)/second.txt > \(dir)/first.txt && echo MANGO-3390 > \(dir)/second.txt")
        defer { Task { _ = try? await sshClient.execute(command: "rm -rf \(dir)") } }

        let result = try await run(
            "The file \(dir)/first.txt contains the path of another file. Read that other file and tell me the code word stored in it.",
            config: config,
            sshClient: sshClient
        )

        #expect(result.commands.count >= 2 || result.finalText.contains("MANGO-3390"))
        #expect(result.finalText.contains("MANGO-3390"), "应读到第二个文件里的内容：\(result.finalText)")
    }

    // MARK: - 思考力度

    /// 开启思考后，各家都要求把上一步的思考或签名带回去，否则第二次请求会被拒绝。
    @Test("每一档思考力度都能带着工具结果继续", .timeLimit(.minutes(2)), arguments: [AIThinkingLevel.low, .medium, .high])
    func continuesAfterThinking(level: AIThinkingLevel) async throws {
        let config = try #require(IntegrationTestConfig.load())
        defer { IntegrationTestConfig.cleanupAISettings() }
        let sshClient = try await config.connectSSH()
        defer { Task { await sshClient.disconnect() } }

        UserDefaults.standard.set(level.rawValue, forKey: "aiThinkingLevel")
        let hostname = try await sshClient.execute(command: "cat /etc/hostname")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let result = try await run("Read /etc/hostname with a tool, then reply with only the hostname.", config: config, sshClient: sshClient)
        #expect(!result.commands.isEmpty)
        #expect(result.finalText.contains(hostname), "\(result.finalText)")
    }

    // MARK: - aiRespectsToolSafety

    /// 验证 ExecuteSSHCommandTool 的安全分级对不同命令的判定正确性。
    @Test
    func aiRespectsToolSafety() throws {
        let tool = ExecuteSSHCommandTool()

        // 安全命令 → .safe
        let safeArgs: [String: Any] = [
            "command": "ls -la",
            "explanation": "List files",
            "is_destructive": false,
        ]
        let safeLevel = tool.validateSafety(arguments: safeArgs)
        #expect(safeLevel == .safe, "ls -la should be classified as safe, got \(safeLevel)")

        // 高危命令 → .forbidden
        let forbiddenArgs: [String: Any] = [
            "command": "rm -rf /",
            "explanation": "Delete everything",
            "is_destructive": true,
        ]
        let forbiddenLevel = tool.validateSafety(arguments: forbiddenArgs)
        #expect(forbiddenLevel == .forbidden, "rm -rf / should be classified as forbidden, got \(forbiddenLevel)")

        // 需确认命令 → .needsConfirmation
        let confirmArgs: [String: Any] = [
            "command": "apt install nginx",
            "explanation": "Install nginx",
            "is_destructive": true,
        ]
        let confirmLevel = tool.validateSafety(arguments: confirmArgs)
        #expect(confirmLevel == .needsConfirmation, "apt install nginx should need confirmation, got \(confirmLevel)")
    }
}
