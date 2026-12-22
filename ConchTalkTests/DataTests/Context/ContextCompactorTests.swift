/// 文件说明：ContextCompactorTests，验证上下文压缩摘要消息的类型与内容。
import Testing
@testable import ConchTalk
import Foundation

@Suite("ContextCompactor")
struct ContextCompactorTests {

    /// 构造可触发压缩的 ContextCompactor 及全内存依赖。
    private func makeCompactor(summaryText: String, aiService: MockAIService = MockAIService()) -> ContextCompactor {
        aiService.simpleMessageResult = summaryText
        let memoryService = MockMemoryService()
        let entryStore = MockMemoryEntryStore()
        let retainService = RetainService(
            aiService: aiService,
            memoryWriter: memoryService,
            entryStore: entryStore
        )
        let reflectService = ReflectService(
            aiService: aiService,
            entryStore: entryStore,
            memoryWriter: memoryService,
            memoryReader: memoryService
        )
        return ContextCompactor(
            aiService: aiService,
            retainService: retainService,
            reflectService: reflectService
        )
    }

    /// 预留 20_000 token，最近这么多内容保持原样。
    private let budget = ContextBudget(maxTokens: 100_000)

    /// 30 条 × 约 1000 token，头部约 10 条要被压缩。
    private func makeLargeHistory() -> [Message] {
        let filler = String(repeating: "x", count: 4_000)
        return (0..<30).map { i in
            TestFixtures.makeMessage(role: i % 2 == 0 ? .user : .assistant, content: "\(i) " + filler)
        }
    }

    @Test("较早的对话换成一份交接说明，最近的保持原样")
    func replacesOldMessagesWithNote() async throws {
        let history = makeLargeHistory()
        let compactor = makeCompactor(summaryText: "FAKE SUMMARY OF EARLIER WORK")
        let compacted = try #require(await compactor.compact(serverID: UUID(), messages: history, budget: budget))

        let note = try #require(compacted.first)
        #expect(note.role == .system)
        #expect(note.systemMessageType == .aiContext)
        #expect(note.content.contains("FAKE SUMMARY OF EARLIER WORK"))
        #expect(note.content.contains("[Context compacted"))
        #expect(compacted.count < history.count)
        #expect(compacted.dropFirst().map(\.id) == history.suffix(compacted.count - 1).map(\.id))
        #expect(compacted.dropFirst().allSatisfy { $0.hasStaleThinking })
    }

    @Test("内容不多时没有可以压缩的")
    func nothingToCompact() async {
        let compactor = makeCompactor(summaryText: "UNUSED")
        #expect(await compactor.compact(serverID: UUID(), messages: Array(makeLargeHistory().prefix(5)), budget: budget, mustShrink: true) == nil)
    }

    @Test("交接说明没写成：不急就原样返回，必须腾空间时直接删掉")
    func summaryFailure() async throws {
        let compactor = makeCompactor(summaryText: "  ")
        #expect(await compactor.compact(serverID: UUID(), messages: makeLargeHistory(), budget: budget) == nil)
        let compacted = try #require(await compactor.compact(serverID: UUID(), messages: makeLargeHistory(), budget: budget, mustShrink: true))
        #expect(compacted[0].content.contains("could not be summarised"))
    }

    /// 一个问题之后连续很多步：问题本身落在被压缩的那一段。
    private func longRun(callsPerReply: Int) -> [Message] {
        [Message(role: .user, content: "fix nginx")] + (0..<30).map { index in
            var call = TestFixtures.makeToolCall(id: "c\(index)", arguments: ["command": "step \(index)"])
            call.responseID = "r\(index / callsPerReply)"
            return Message(role: .command, content: "", toolCall: call, toolOutput: String(repeating: "y", count: 4_000))
        }
    }

    /// 一次读取文件的结果，需要的内容在输出中间。
    private func fileRead(_ index: Int, length: Int = 12_000) -> Message {
        let filler = String(repeating: "log line ok\n", count: length / 24)
        return Message(
            role: .command, content: "",
            toolCall: TestFixtures.makeToolCall(id: "c\(index)", toolName: "read_file", arguments: ["path": "log\(index)"]),
            toolOutput: filler + "release code: CODE-\(index)\n" + filler
        )
    }

    private func notePrompt(for history: [Message], maxTokens: Int) async throws -> String {
        let aiService = MockAIService()
        let compactor = makeCompactor(summaryText: "S", aiService: aiService)
        _ = try #require(await compactor.compact(serverID: UUID(), messages: history, budget: ContextBudget(maxTokens: maxTokens)))
        let prompts = aiService.callHistory.compactMap(\.message)
        return try #require(prompts.first { $0.contains("Write the handoff note") })
    }

    @Test("写交接说明时能看到完整输出，包括之前缩短过的")
    func noteWriterSeesFullOutput() async throws {
        var history = [Message(role: .user, content: "collect the codes")] + (0..<10).map { fileRead($0) }
        history[1].resultForModel = "[Older read_file output shortened]"
        let prompt = try await notePrompt(for: history, maxTokens: 60_000)
        #expect(prompt.contains("CODE-0"))
        #expect(prompt.contains("CODE-1"))
        #expect(!prompt.contains("omitted from the middle"))
    }

    @Test("输出太多时缩短每一条，不超出窗口")
    func noteWriterStaysWithinWindow() async throws {
        let history = [Message(role: .user, content: "collect the codes")] + (0..<60).map { fileRead($0) }
        let prompt = try await notePrompt(for: history, maxTokens: 60_000)
        #expect(TokenEstimator().estimateTokens(prompt) < 40_000)
        #expect(prompt.contains(#""path":"log0""#) || prompt.contains(#""path": "log0""#))
        #expect(prompt.contains("omitted from the middle"))
    }

    @Test("用户最近一次的要求原样保留")
    func keepsLatestRequest() async throws {
        let compacted = try #require(await makeCompactor(summaryText: "S").compact(serverID: UUID(), messages: longRun(callsPerReply: 1), budget: budget))
        #expect(compacted[1].role == .user)
        #expect(compacted[1].content == "fix nginx")
    }

    @Test("不会把一次回复的几个调用切成两半", arguments: [2, 3, 4, 7])
    func neverSplitsAReply(callsPerReply: Int) async throws {
        let compacted = try #require(await makeCompactor(summaryText: "S").compact(serverID: UUID(), messages: longRun(callsPerReply: callsPerReply), budget: budget))
        let kept = compacted.compactMap { $0.toolCall?.responseID }
        let first = try #require(kept.first)
        #expect(kept.filter { $0 == first }.count == callsPerReply)
    }
}
