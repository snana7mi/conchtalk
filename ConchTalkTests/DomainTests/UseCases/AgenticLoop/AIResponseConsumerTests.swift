/// 文件说明：AIResponseConsumerTests，验证 AI 流式响应消费逻辑。
import Testing
@testable import ConchTalk

@Suite("AIResponseConsumer")
struct AIResponseConsumerTests {
    private func consume(
        _ deltas: [StreamingDelta],
        onReasoning: @MainActor @Sendable (String) -> Void = { _ in },
        onContent: @MainActor @Sendable (String) -> Void = { _ in },
        onRetrying: @MainActor @Sendable (Bool) -> Void = { _ in }
    ) async throws -> AIReply {
        let (stream, continuation) = AsyncStream<StreamingDelta>.makeStream()
        deltas.forEach { continuation.yield($0) }
        continuation.finish()
        return try await AIResponseConsumer.consume(
            stream: stream, onReasoning: onReasoning, onContent: onContent, onRetrying: onRetrying
        )
    }

    @Test("消费纯文本响应")
    func consumeTextResponse() async throws {
        var lastContent = ""
        let reply = try await consume([.content("Hello"), .content(" world"), .done], onContent: { lastContent = $0 })
        #expect(reply.text == "Hello world")
        #expect(reply.reasoning == nil)
        #expect(reply.toolCalls.isEmpty)
        #expect(lastContent == "Hello world")
    }

    @Test("消费 reasoning + content 响应")
    func consumeReasoningAndContent() async throws {
        let reply = try await consume([.reasoning("thinking..."), .content("answer"), .done])
        #expect(reply.text == "answer")
        #expect(reply.reasoning == "thinking...")
    }

    @Test("先说话再调用工具：正文和全部调用都保留，顺序不变")
    func textAndToolCalls() async throws {
        let reply = try await consume([
            .reasoning("thinking"),
            .content("Checking."),
            .toolCall(TestFixtures.makeToolCall(id: "call_1", toolName: "ls")),
            .toolCall(TestFixtures.makeToolCall(id: "call_2", toolName: "cat")),
            .done,
        ])
        #expect(reply.text == "Checking.")
        #expect(reply.reasoning == "thinking")
        #expect(reply.toolCalls.map(\.toolName) == ["ls", "cat"])
    }

    @Test("同一次回复的调用共享 responseID，不同回复不同；服务商给出的保留")
    func responseIDs() async throws {
        let first = try await consume([.toolCall(TestFixtures.makeToolCall(id: "1")), .toolCall(TestFixtures.makeToolCall(id: "2")), .done])
        let second = try await consume([.toolCall(TestFixtures.makeToolCall(id: "3")), .done])
        let ids = first.toolCalls.map(\.responseID)
        #expect(ids[0] != nil && ids[0] == ids[1])
        #expect(second.toolCalls[0].responseID != ids[0])

        var call = TestFixtures.makeToolCall()
        call.responseID = "msg_1"
        #expect(try await consume([.toolCall(call), .done]).toolCalls[0].responseID == "msg_1")
    }

    @Test("只有空白的正文不算说了话")
    func blankTextWithToolCall() async throws {
        let reply = try await consume([.content("\n\n"), .toolCall(TestFixtures.makeToolCall()), .done])
        #expect(reply.text.isEmpty)
        #expect(reply.toolCalls.count == 1)
    }

    @Test("流中错误抛出")
    func streamError() async {
        await #expect(throws: AIServiceError.self) {
            try await consume([.content("part"), .error(AIServiceError.invalidResponse)])
        }
    }

    @Test("空 content 有 reasoning 时使用占位文案")
    func emptyContentWithReasoning() async throws {
        let reply = try await consume([.reasoning("deep thinking"), .done])
        #expect(reply.text == AIResponseConsumer.emptyReplyText(hadReasoning: true))
        #expect(reply.reasoning == "deep thinking")
    }

    @Test("空 content 无 reasoning 时使用兜底文案")
    func emptyContentNoReasoning() async throws {
        let reply = try await consume([.done])
        #expect(reply.text == AIResponseConsumer.emptyReplyText(hadReasoning: false))
        #expect(reply.reasoning == nil)
    }

    @Test("重试后之前收到的部分作废，界面上也清空")
    func retryDiscardsPartialReply() async throws {
        var shown: [String] = []
        var states: [Bool] = []
        let reply = try await consume(
            [.reasoning("old"), .content("old"), .toolCall(TestFixtures.makeToolCall()), .retrying, .content("new"), .done],
            onContent: { shown.append($0) },
            onRetrying: { states.append($0) }
        )
        #expect(reply.text == "new")
        #expect(reply.reasoning == nil)
        #expect(reply.toolCalls.isEmpty)
        #expect(shown == ["old", "", "new"])
        #expect(states == [true, false])
    }

    @Test("重试后还是什么都没有时，不会一直显示正在重试")
    func retryWithoutOutput() async throws {
        var states: [Bool] = []
        _ = try await consume([.retrying, .done], onRetrying: { states.append($0) })
        #expect(states == [true, false])
    }
}
