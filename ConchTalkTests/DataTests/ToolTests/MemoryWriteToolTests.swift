/// 文件说明：MemoryWriteToolTests，验证用户要求记住、更正或忘掉时使用的工具。
import Foundation
import Testing
@testable import ConchTalk

@Suite("MemoryWriteTool")
@MainActor
struct MemoryWriteToolTests {
    private let serverID = UUID()
    private let memory: MemoryService
    private let tool: MemoryWriteTool

    init() throws {
        memory = ChatViewModelTestSupport.makeMemoryService(store: try ChatViewModelTestSupport.makeInMemoryStore(), aiService: MockAIService())
        tool = MemoryWriteTool(serverID: serverID, memoryService: memory)
    }

    private func run(_ arguments: [String: Any]) async throws -> ToolExecutionResult {
        try await tool.execute(arguments: arguments, sshClient: MockSSHClient())
    }

    @Test("保存、更正、忘掉")
    func savesCorrectsAndForgets() async throws {
        let saved = try await run(["content": "应用在 3017 端口"])
        let first = try #require(try await memory.facts(for: serverID).first)
        #expect(saved.isSuccess)
        #expect(saved.output.contains("[\(first.reference)]"))
        #expect(first.source == .user)

        #expect(try await run(["content": "应用在 3020 端口", "forget": [first.reference]]).isSuccess)
        let second = try #require(try await memory.facts(for: serverID).first)
        #expect(second.content == "应用在 3020 端口")

        #expect(try await run(["forget": [second.reference]]).output == "Forgotten:\n- 应用在 3020 端口")
        #expect(try await memory.facts(for: serverID).isEmpty)
    }

    @Test("没存成时明确告诉模型")
    func reportsRefusal() async throws {
        for arguments in [["content": "数据库密码是 hunter2xyz"], ["forget": ["abcdef"]]] as [[String: Any]] {
            let result = try await run(arguments)
            #expect(!result.isSuccess)
            #expect(result.output.hasPrefix("NOT SAVED"))
        }
        await #expect(throws: (any Error).self) { try await run(["explanation": "nothing to do"]) }
        #expect(try await memory.facts(for: serverID).isEmpty)
    }

    @Test("只改 App 自己的记忆，不需要审批，聊天里也不算改动服务器")
    func isSafe() {
        #expect(tool.validateSafety(arguments: ["content": "x"]) == .safe)
        let call = TestFixtures.makeToolCall(toolName: MemoryWriteTool.toolName, arguments: ["content": "x"])
        #expect(!ToolDisplayInfo.changesServer(call))
    }
}
