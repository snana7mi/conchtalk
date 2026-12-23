/// 文件说明：ContextCompactorTests，验证上下文压缩摘要消息的类型与内容。
import Testing
@testable import ConchTalk
import Foundation

@Suite("ContextCompactor")
struct ContextCompactorTests {

    /// 构造可触发压缩的 ContextCompactor 及全内存依赖。
    private func makeCompactor(summaryText: String, aiService: MockAIService = MockAIService()) -> ContextCompactor {
        aiService.simpleMessageResult = summaryText
        return ContextCompactor(aiService: aiService, memoryService: nil)
    }

    /// 预留 20_000 token，最近这么多内容保持原样。
    private let budget = ContextBudget(maxTokens: 100_000)

    /// 30 条 × 约 1000 token，头部约 10 条要被压缩。
    private func makeLargeHistory() -> [Message] {
        let filler = String(repeating: "x", count: 4_000)
        let start = Date(timeIntervalSinceNow: -3_600)
        return (0..<30).map { i in
            TestFixtures.makeMessage(role: i % 2 == 0 ? .user : .assistant, content: "\(i) " + filler, timestamp: start.addingTimeInterval(Double(i)))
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
        // 聊天记录按时间排序，说明必须正好落在它代替的和留下的中间
        let replaced = history.count - (compacted.count - 1)
        #expect(history[replaced - 1].timestamp < note.timestamp)
        #expect(note.timestamp < history[replaced].timestamp)
    }

    @Test("被压缩的对话里值得长期记住的内容整理进记忆")
    @MainActor
    func learnsFromReplacedMessages() async throws {
        let aiService = MockAIService()
        aiService.simpleMessageHandler = { $0.contains("long-term memory") ? #"{"save": ["App runs on port 3017"]}"# : "NOTE" }
        let memory = ChatViewModelTestSupport.makeMemoryService(store: try ChatViewModelTestSupport.makeInMemoryStore(), aiService: aiService)
        let serverID = UUID()
        let compactor = ContextCompactor(aiService: aiService, memoryService: memory)
        _ = try #require(await compactor.compact(serverID: serverID, messages: makeLargeHistory(), budget: budget))
        for _ in 0..<100 where try await memory.facts(for: serverID).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(try await memory.facts(for: serverID).map(\.content) == ["App runs on port 3017"])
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

        // 上一份交接说明还在，不能跟着一起丢掉
        let note = Message(role: .system, content: "\(Message.handoffNoteHeading)\nEARLIER NOTE", systemMessageType: .aiContext)
        let again = try #require(await compactor.compact(serverID: UUID(), messages: [note] + makeLargeHistory(), budget: budget, mustShrink: true))
        #expect(again[0].id == note.id)
        #expect(again[1].content.contains("could not be summarised"))
    }

    @Test("刚写失败过就不再请求交接说明，直接删掉")
    func skipsNote() async throws {
        let aiService = MockAIService()
        let compactor = makeCompactor(summaryText: "UNUSED", aiService: aiService)
        let compacted = try #require(await compactor.compact(
            serverID: UUID(), messages: makeLargeHistory(), budget: budget, mustShrink: true, writesNote: false
        ))
        #expect(compacted[0].content.contains("could not be summarised"))
        #expect(aiService.callHistory.isEmpty)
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

    @Test("放不下全部原文时，先每条少带一点，再考虑之前缩短过的版本")
    func noteWriterPrefersOriginals() async throws {
        // 每条原文约 6_000 token，要压缩的约有 7 条，超过能带的 32_000
        var history = [Message(role: .user, content: "collect the codes")] + (0..<10).map { fileRead($0, length: 24_000) }
        for index in 1...3 { history[index].resultForModel = "[Older read_file output shortened]" }
        let prompt = try await notePrompt(for: history, maxTokens: 60_000)
        #expect(prompt.contains("omitted from the middle"))
        #expect(!prompt.contains("[Older read_file output shortened]"))
    }

    @Test("输出太多时缩短每一条，不超出窗口")
    func noteWriterStaysWithinWindow() async throws {
        let history = [Message(role: .user, content: "collect the codes")] + (0..<60).map { fileRead($0) }
        let prompt = try await notePrompt(for: history, maxTokens: 60_000)
        #expect(TokenEstimator().estimateTokens(prompt) < 40_000)
        #expect(prompt.contains(#""path":"log0""#) || prompt.contains(#""path": "log0""#))
        #expect(prompt.contains("omitted from the middle"))
    }

    @Test("模型说要压缩的对话太长：只带一半再写一次，还是太长就算了", arguments: [80_000, 1_000])
    func noteWriterRetriesWithLess(longestAccepted: Int) async throws {
        let aiService = MockAIService()
        aiService.simpleMessageHandler = { prompt in
            guard prompt.count <= longestAccepted else { throw AIServiceError.apiError(statusCode: 413, message: "too large") }
            return "NOTE"
        }
        let history = [Message(role: .user, content: "collect the codes")] + (0..<10).map { fileRead($0, length: 24_000) }
        let compacted = await ContextCompactor(aiService: aiService, memoryService: nil)
            .compact(serverID: UUID(), messages: history, budget: ContextBudget(maxTokens: 60_000))
        #expect((compacted?.first?.content.contains("NOTE") == true) == (longestAccepted == 80_000))
        let lengths = aiService.callHistory.compactMap(\.message?.count)
        try #require(lengths.count == 2)
        #expect(lengths[1] < lengths[0] * 2 / 3)
    }

    @Test("用户最近一次的要求原样保留")
    func keepsLatestRequest() async throws {
        let compacted = try #require(await makeCompactor(summaryText: "S").compact(serverID: UUID(), messages: longRun(callsPerReply: 1), budget: budget))
        #expect(compacted[1].role == .user)
        #expect(compacted[1].content == "fix nginx")
    }

    @Test("一条消息自己就太长：以前说的可以压缩，正在等回答的不动", arguments: [false, true])
    func foldsLongMessage(isWaiting: Bool) async {
        let long = Message(role: .user, content: String(repeating: "x", count: 120_000))
        let compacted = await makeCompactor(summaryText: "S").compact(
            serverID: UUID(), messages: [long], includesRequest: isWaiting, budget: budget, mustShrink: true
        )
        #expect(compacted?.map(\.isHandoffNote) == (isWaiting ? nil : [true]))
    }

    @Test("不会把一次回复的几个调用切成两半", arguments: [2, 3, 4, 7])
    func neverSplitsAReply(callsPerReply: Int) async throws {
        let compacted = try #require(await makeCompactor(summaryText: "S").compact(serverID: UUID(), messages: longRun(callsPerReply: callsPerReply), budget: budget))
        let kept = compacted.compactMap { $0.toolCall?.responseID }
        let first = try #require(kept.first)
        #expect(kept.filter { $0 == first }.count == callsPerReply)
    }
}
