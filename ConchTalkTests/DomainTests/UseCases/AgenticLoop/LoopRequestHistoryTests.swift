/// 文件说明：LoopRequestHistoryTests，检查主循环每次请求模型时带上的历史是否完整。
@testable import ConchTalk
import Foundation
import Testing

@Suite("主循环每次请求携带的历史")
struct LoopRequestHistoryTests {

    private func toolCall(_ id: String, _ name: String = "tool_a") -> ToolCall {
        ToolCall(id: id, toolName: name, argumentsJSON: Data("{}".utf8), explanation: name)
    }

    /// 模型在一次请求里实际能看到的消息。
    private func visible(_ record: MockAIService.CallRecord) -> [(role: String, content: String)] {
        var messages = MessageBuilder.build(from: record.history ?? [])
        if record.method == "sendMessageStreaming", let message = record.message {
            messages.append(["role": "user", "content": message])
        }
        return messages.map { ($0["role"] as? String ?? "", $0["content"] as? String ?? "") }
    }

    @Test("工具执行后的每次请求都带着用户这次的问题，且只有一份")
    func everyRequestCarriesTheUserMessage() async throws {
        let ai = MockAIService()
        ai.streamingResponses = [
            [.toolCall(toolCall("1")), .done],
            [.toolCall(toolCall("2")), .done],
            [.content("done"), .done],
        ]
        let registry = MockToolRegistry()
        registry.register(MockTool(name: "tool_a"))
        let useCase = ExecuteNaturalLanguageCommandUseCase(aiService: ai, sshClient: MockSSHClient(), toolRegistry: registry)

        _ = try await useCase.execute(
            userMessage: "restart nginx",
            conversationHistory: [Message(role: .user, content: "hello"), Message(role: .assistant, content: "hi")],
            serverContext: ""
        )

        let requests = ai.callHistory.filter { $0.method.hasSuffix("Streaming") }
        #expect(requests.count == 3)
        for (index, request) in requests.enumerated() {
            let messages = visible(request)
            #expect(messages.filter { $0.role == "user" && $0.content == "restart nginx" }.count == 1, "第 \(index + 1) 次请求")
        }
        // 顺序：旧对话 → 这次的问题 → 工具调用与结果
        #expect(visible(requests[2]).map(\.role) == ["user", "assistant", "user", "assistant", "tool", "assistant", "tool"])
    }

    @Test("子任务执行工具后仍带着交给它的任务")
    func subagentKeepsItsTask() async throws {
        let ai = MockAIService()
        ai.streamingResponses = [
            [.toolCall(toolCall("1")), .done],
            [.content("done"), .done],
        ]
        let registry = MockToolRegistry()
        registry.register(MockTool(name: "tool_a"))
        let useCase = ExecuteNaturalLanguageCommandUseCase(aiService: ai, sshClient: MockSSHClient(), toolRegistry: registry)

        _ = try await useCase.execute(userMessage: "find large logs", conversationHistory: [], serverContext: "")

        let last = try #require(ai.callHistory.last)
        #expect(visible(last).first?.content == "find large logs")
    }
}
