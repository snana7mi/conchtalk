/// 文件说明：AgentLoopTests，验证主循环的规则：每个调用都有结果、何时停下、停下时留下什么。
import Foundation
import Testing
@testable import ConchTalk

@Suite("Agent loop")
struct AgentLoopTests {
    /// 输出一点内容后一直运行，直到被取消。
    private nonisolated final class EndlessTool: ToolProtocol, @unchecked Sendable {
        let name = "execute_ssh_command"
        let description = ""
        let parametersSchema: [String: Any] = [:]
        let hasStarted = LockedBox(false)

        func validateSafety(arguments: [String: Any]) -> SafetyLevel { .safe }
        func execute(arguments: [String: Any], sshClient: SSHClientProtocol) async throws -> ToolExecutionResult {
            try await execute(arguments: arguments, sshClient: sshClient, onOutput: { _ in })
        }
        func execute(
            arguments: [String: Any], sshClient: SSHClientProtocol, onOutput: @escaping @Sendable (String) async -> Void
        ) async throws -> ToolExecutionResult {
            await onOutput("halfway")
            hasStarted.set(true)
            try await Task.sleep(for: .seconds(60))
            return ToolExecutionResult(output: "finished")
        }
    }

    /// 一直运行，直到被取消。
    private nonisolated final class EndlessSubagentRunner: SubagentRunning, @unchecked Sendable {
        let hasStarted = LockedBox(false)

        func run(tasks: [SubagentTask]) async -> [SubagentResult] {
            hasStarted.set(true)
            try? await Task.sleep(for: .seconds(60))
            return tasks.map {
                SubagentResult(subagentName: $0.subagentType, task: $0.prompt, outcome: "", succeeded: false, errorSummary: "cancelled")
            }
        }
    }

    private let ai = MockAIService()
    private let registry = MockToolRegistry()

    private func makeUseCase(maxIterations: Int = 50) -> ExecuteNaturalLanguageCommandUseCase {
        ExecuteNaturalLanguageCommandUseCase(
            aiService: ai, sshClient: MockSSHClient(), toolRegistry: registry, serverID: UUID(), maxIterations: maxIterations
        )
    }

    private func call(_ id: String, _ name: String = "read_file", _ arguments: [String: Any] = [:]) -> ToolCall {
        TestFixtures.makeToolCall(id: id, toolName: name, arguments: arguments.isEmpty ? ["path": "/\(id)"] : arguments)
    }

    private func reply(_ calls: ToolCall..., text: String? = nil) -> [StreamingDelta] {
        (text.map { [.content($0)] } ?? []) + calls.map { .toolCall($0) } + [.done]
    }

    /// 某次请求里各个调用的结果，按调用 ID 索引。
    private func results(inRequest index: Int) throws -> [String: String] {
        let history = try #require(ai.callHistory[index].history)
        return Dictionary(uniqueKeysWithValues: history.compactMap { message in
            message.toolCall.map { ($0.id, ToolResultText.text(for: message)) }
        })
    }

    // MARK: - 每个调用都有结果

    @Test("用户拒绝后，同一回复里剩下的调用不执行，但都有交代")
    func denialSkipsTheRest() async throws {
        let write = MockTool(name: "write_file", safetyLevel: .needsConfirmation)
        let read = MockTool(name: "read_file")
        registry.register(write)
        registry.register(read)
        ai.streamingResponses = [reply(call("w", "write_file"), call("a"), call("b")), reply(text: "Understood.")]

        let useCase = makeUseCase()
        useCase.onToolCallNeedsConfirmation = { _ in .denied }
        let messages = try await useCase.execute(userMessage: "go", conversationHistory: [], serverContext: "")

        #expect(write.executeCalled + read.executeCalled == 0)
        let results = try results(inRequest: 1)
        #expect(results["w"] == ToolResultText.denied)
        #expect(results["a"]?.hasPrefix("NOT RUN") == true && results["b"]?.hasPrefix("NOT RUN") == true)
        // 没有轮到的调用不出现在聊天里
        #expect(messages.map(\.role) == [.system, .assistant])
        #expect(messages[0].toolCall?.outcome?.status == .denied)
    }

    @Test("审批没有人回应：不执行，也不再要求别的操作")
    func unansweredApproval() async throws {
        let write = MockTool(name: "write_file", safetyLevel: .needsConfirmation)
        registry.register(write)
        ai.streamingResponses = [reply(call("w", "write_file")), reply(call("again", "write_file")), reply(text: "Waiting for you.")]

        let useCase = makeUseCase()
        let asked = LockedBox(0)
        useCase.onToolCallNeedsConfirmation = { _ in
            asked.withValue { $0 += 1 }
            return .expired
        }
        let messages = try await useCase.execute(userMessage: "go", conversationHistory: [], serverContext: "")

        #expect(asked.value == 1)
        #expect(write.executeCalled == 0)
        #expect(try results(inRequest: 1)["w"] == ToolResultText.unanswered)
        #expect(messages.last?.content == "Waiting for you.")
    }

    @Test("参数不是合法 JSON、没传完、工具不存在：不执行，说明原因")
    func unusableCalls() async throws {
        let read = MockTool(name: "read_file")
        registry.register(read)
        let broken = ToolCall(id: "broken", toolName: "read_file", argumentsJSON: Data("{".utf8), explanation: "")
        var truncated = broken
        truncated.truncatedByMaxTokens = true
        ai.streamingResponses = [
            [.toolCall(broken), .toolCall(call("unknown", "no_such_tool")), .done],
            [.toolCall(truncated), .done],
            reply(text: "done"),
        ]
        _ = try await makeUseCase().execute(userMessage: "go", conversationHistory: [], serverContext: "")

        #expect(read.executeCalled == 0)
        let first = try results(inRequest: 1)
        #expect(first["broken"]?.contains("not a valid JSON object") == true)
        #expect(first["unknown"]?.contains("Available tools: read_file") == true)
        #expect(ai.callHistory[2].message == ExecuteNaturalLanguageCommandUseCase.truncatedToolCallOutput)
    }

    // MARK: - 说的话和推理

    @Test("先说的话单独成一条消息，推理跟着它；没说话时推理跟着第一个调用")
    func interimText() async throws {
        registry.register(MockTool(name: "read_file"))
        ai.streamingResponses = [
            [.reasoning("r1")] + reply(call("a"), text: "Checking."),
            [.reasoning("r2")] + reply(call("b"), call("c")),
            reply(text: "Done."),
        ]
        let messages = try await makeUseCase().execute(userMessage: "go", conversationHistory: [], serverContext: "")
        #expect(messages.map(\.role) == [.assistant, .command, .command, .command, .assistant])
        #expect(messages.map(\.reasoningContent) == ["r1", nil, "r2", nil, nil])
        #expect(messages[0].content == "Checking.")
    }

    @Test("界面按顺序得知每一步：排队、等待批准、开始、输出，然后是结果")
    func stepEvents() async throws {
        registry.register(MockTool(name: "write_file", safetyLevel: .needsConfirmation, executeResult: ToolExecutionResult(output: "ok")))
        ai.streamingResponses = [reply(call("a", "write_file"), text: "Writing."), reply(text: "Done.")]
        var log: [String] = []
        let useCase = makeUseCase()
        useCase.onToolCallNeedsConfirmation = { _ in .approvedOnce }
        useCase.onToolStep = { event in
            switch event {
            case .planned(let calls): log.append("planned \(calls.count)")
            case .awaitingApproval(let call): log.append("approval \(call.id)")
            case .running(let call): log.append("running \(call.id)")
            case .output(_, let text): log.append("output \(text)")
            case .skipped(let id): log.append("skipped \(id)")
            }
        }
        useCase.onIntermediateMessage = { log.append("message \($0.role.rawValue)") }
        _ = try await useCase.execute(userMessage: "go", conversationHistory: [], serverContext: "")
        #expect(log == [
            "planned 1", "message assistant", "approval a", "running a", "output ok", "message command", "message assistant",
        ])
    }

    // MARK: - 何时停下

    @Test("同样的调用反复得到同样的结果：第 3 次提醒，第 5 次停下")
    func repeatedCalls() async throws {
        let read = MockTool(name: "read_file", executeResult: ToolExecutionResult(output: "same"))
        registry.register(read)
        ai.streamingResponses = (0..<5).map { reply(call("c\($0)", "read_file", ["path": "/a"])) } + [reply(text: "Giving up.")]
        let messages = try await makeUseCase().execute(userMessage: "go", conversationHistory: [], serverContext: "")

        #expect(read.executeCalled == 5)
        #expect(try results(inRequest: 2)["c1"] == "same")
        #expect(try results(inRequest: 3)["c2"]?.contains("returned the same result 3 times") == true)
        // 提醒只给模型看
        #expect(messages.filter { $0.role == .command }.allSatisfy { $0.toolOutput == "same" && $0.resultForModel == nil })
        #expect(messages.last?.content == "Giving up.")
    }

    @Test("命中禁止规则后不再执行任何工具；模型坚持调用时给出说明后结束")
    func blockedCommandEndsToolUse() async throws {
        let run = MockTool(name: "execute_ssh_command", safetyLevel: .forbidden)
        let read = MockTool(name: "read_file")
        registry.register(run)
        registry.register(read)
        ai.streamingResponses = [
            reply(call("x", "execute_ssh_command", ["command": "rm -rf /"]), call("a")),
            reply(call("b")), reply(call("c")), reply(text: "never requested"),
        ]
        let messages = try await makeUseCase().execute(userMessage: "go", conversationHistory: [], serverContext: "")

        #expect(run.executeCalled + read.executeCalled == 0)
        #expect(ai.callHistory.count == 3)
        #expect(messages.count == 2)
        #expect(messages[0].toolCall?.outcome?.status == .blocked)
        #expect(messages[1].systemMessageType == .error)
        #expect(try results(inRequest: 2)["b"]?.hasPrefix("NOT RUN") == true)
    }

    @Test("提问后结束，等用户回答；后面的调用不执行")
    func askUserEndsTheRun() async throws {
        let read = MockTool(name: "read_file")
        registry.register(read)
        registry.register(AskUserTool())
        ai.streamingResponses = [reply(call("q", AskUserTool.toolName, ["question": "Which one?"]), call("a"))]
        let messages = try await makeUseCase().execute(userMessage: "go", conversationHistory: [], serverContext: "")
        #expect(read.executeCalled == 0)
        #expect(ai.callHistory.count == 1)
        #expect(messages.map(\.content) == ["Which one?"])
    }

    @Test("执行途中停止：留下这一步和已有的输出")
    func cancelledStep() async throws {
        let tool = EndlessTool()
        registry.register(tool)
        ai.streamingResponses = [reply(call("a", "execute_ssh_command", ["command": "sleep 60"]))]
        let useCase = makeUseCase()
        let task = Task { try await useCase.execute(userMessage: "go", conversationHistory: [], serverContext: "") }
        while !tool.hasStarted.value { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }

        let step = try #require(useCase.recordedMessages.last)
        #expect(step.toolCall?.outcome?.status == .cancelled)
        #expect(step.toolOutput == "halfway")
    }

    @Test("几个调用一起执行时停止：每个都留下，已经完成的保留真实结果")
    func cancelledBatch() async throws {
        let endless = EndlessTool()
        registry.register(endless)
        registry.register(MockTool(name: "read_file", executeResult: ToolExecutionResult(output: "content")))
        ai.streamingResponses = [reply(
            call("a", "execute_ssh_command", ["command": "sleep 60"]), call("b"), call("c", "execute_ssh_command", ["command": "sleep 61"]),
            call("d", "not_a_tool")
        )]
        let useCase = makeUseCase()
        let finished = LockedBox(0)
        useCase.onToolStep = { step in
            if case .output(callID: "b", text: _) = step { finished.set(finished.value + 1) }
        }
        let task = Task { try await useCase.execute(userMessage: "go", conversationHistory: [], serverContext: "") }
        while !endless.hasStarted.value || finished.value == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }

        let steps = useCase.recordedMessages
        #expect(steps.map { $0.toolCall?.id } == ["a", "b", "c"])
        #expect(steps.map { $0.toolCall?.outcome?.status } == [.cancelled, .succeeded, .cancelled])
        #expect(steps.map(\.toolOutput) == ["halfway", "content", "halfway"])
    }

    @Test("子 agent 执行途中停止：留下这一步")
    func cancelledSubagent() async throws {
        let runner = EndlessSubagentRunner()
        registry.register(MockTool(name: DispatchSubagentTool.toolName))
        ai.streamingResponses = [reply(
            call("a", DispatchSubagentTool.toolName, ["tasks": [["subagent_type": "explorer", "prompt": "look"]]])
        )]
        let useCase = makeUseCase()
        useCase.subagentRunner = runner
        let task = Task { try await useCase.execute(userMessage: "go", conversationHistory: [], serverContext: "") }
        while !runner.hasStarted.value { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(useCase.recordedMessages.map { $0.toolCall?.outcome?.status } == [.cancelled])
    }

    @Test("技能激活后提示已加载")
    func skillNotice() async throws {
        registry.register(MockTool(name: "activate_skill", executeResult: ToolExecutionResult(output: #"{"status":"activated","displayName":"Docker"}"#)))
        ai.streamingResponses = [reply(call("a", "activate_skill")), reply(text: "ok")]
        let messages = try await makeUseCase().execute(userMessage: "go", conversationHistory: [], serverContext: "")
        #expect(messages.map(\.systemMessageType) == [nil, .skillLoaded, nil])
    }

    // MARK: - 内容超长

    /// 最早的三条输出可以另外指定长度。
    private func longHistory(results: Int, oldestLength: Int = 5_000) -> [Message] {
        [Message(role: .user, content: "earlier")] + (0..<results).map { index in
            Message(role: .command, content: "", toolCall: call("old\(index)"), toolOutput: String(repeating: "x", count: index < 3 ? oldestLength : 5_000))
        }
    }

    @Test("模型说内容太长：缩短旧输出后再试一次")
    func recoversFromOverflow() async throws {
        let overflow = AIServiceError.apiError(statusCode: 400, message: "This model's maximum context length is 1000 tokens")
        ai.streamingResponses = [[.error(overflow)], reply(text: "ok")]
        let messages = try await makeUseCase().execute(userMessage: "go", conversationHistory: longHistory(results: 11), serverContext: "")
        #expect(messages.last?.content == "ok")
        #expect(ai.callHistory.count == 2)
        #expect(try results(inRequest: 0)["old1"]?.count == 5_000)
        #expect(try results(inRequest: 1)["old1"]?.hasPrefix("[Older read_file output shortened") == true)
        #expect(try results(inRequest: 1)["old10"]?.count == 5_000)
    }

    @Test("模型说内容太长时先写交接说明；没写成就缩短旧输出，不删掉步骤", arguments: [true, false])
    func writesNoteAfterOverflow(canSummarize: Bool) async throws {
        ai.streamingResponses = [[.error(AIServiceError.apiError(statusCode: 413, message: "too large"))], reply(text: "ok")]
        ai.simpleMessageResult = canSummarize ? "HANDOFF" : " "
        let useCase = makeUseCase()
        useCase.contextCompactor = ContextCompactor(aiService: ai, memoryService: nil)
        useCase.maxContextTokens = 40_000
        let history = longHistory(results: 11, oldestLength: 20_000)
        let messages = try await useCase.execute(userMessage: "go", conversationHistory: history, serverContext: "")

        #expect(messages.last?.content == "ok")
        #expect(messages.contains(where: \.isHandoffNote) == canSummarize)
        let retry = try #require(ai.callHistory.last?.history)
        #expect(retry.contains { $0.content.contains("HANDOFF") } == canSummarize)
        #expect(!retry.contains { $0.content.contains("could not be summarised") })
        if !canSummarize {
            let results = try results(inRequest: ai.callHistory.count - 1)
            #expect(results.count == 11)
            #expect(results["old0"]?.hasPrefix("[Older read_file output shortened") == true)
            #expect(results["old10"]?.count == 5_000)
        }
    }

    @Test("缩短以后仍然太长：删掉较早的对话再试一次，写失败过的交接说明不再请求")
    func shrinksTwiceAfterOverflow() async throws {
        let overflow = AIServiceError.apiError(statusCode: 413, message: "too large")
        ai.streamingResponses = [[.error(overflow)], [.error(overflow)], reply(text: "ok")]
        ai.simpleMessageResult = " "
        let useCase = makeUseCase()
        useCase.contextCompactor = ContextCompactor(aiService: ai, memoryService: nil)
        useCase.maxContextTokens = 40_000
        let history = longHistory(results: 11, oldestLength: 20_000)
        let messages = try await useCase.execute(userMessage: "go", conversationHistory: history, serverContext: "")

        #expect(messages.last?.content == "ok")
        #expect(ai.callCount("sendSimpleMessage") == 1)
        let last = try #require(ai.callHistory.last)
        #expect(last.message == "go")
        #expect(last.history?.first?.content.contains("could not be summarised") == true)
        #expect(last.history?.contains { $0.content == "earlier" } == false)
        #expect(try #require(last.history?.count) < history.count)
    }

    @Test("空间用完、交接说明又写不成时，每次请求前只试一遍")
    func asksForNoteOnce() async throws {
        ai.streamingResponses = [reply(text: "ok")]
        ai.simpleMessageResult = " "
        let useCase = makeUseCase()
        useCase.contextCompactor = ContextCompactor(aiService: ai, memoryService: nil)
        useCase.maxContextTokens = 8_000
        _ = try await useCase.execute(userMessage: "go", conversationHistory: longHistory(results: 11), serverContext: "")
        #expect(ai.callCount("sendSimpleMessage") == 1)
    }

    @Test("之前有一条太长的消息：换成交接说明，后面的短消息照常得到回答")
    func recoversFromEarlierLongMessage() async throws {
        ai.streamingResponses = [[.error(AIServiceError.apiError(statusCode: 413, message: "too large"))], reply(text: "ok")]
        ai.simpleMessageResult = "HANDOFF"
        let useCase = makeUseCase()
        useCase.contextCompactor = ContextCompactor(aiService: ai, memoryService: nil)
        useCase.maxContextTokens = 60_000
        let long = Message(role: .user, content: String(repeating: "x", count: 120_000))
        let messages = try await useCase.execute(userMessage: "go", conversationHistory: [long], serverContext: "")

        #expect(messages.last?.content == "ok")
        let retry = try #require(ai.callHistory.last)
        #expect(retry.message == "go")
        #expect(retry.history?.map(\.isHandoffNote) == [true])
    }

    /// 读到的内容很长，头尾可以认出来。
    private func registerLongRead() {
        let log = "FIRST LINE" + String(repeating: "x", count: 15_000) + "LAST LINE"
        registry.register(MockTool(name: "read_file", executeResult: ToolExecutionResult(output: log)))
    }

    @Test("同一次回复里的几份输出加起来就太长：都缩短到模型能接受为止")
    func shortensNewestOutputs() async throws {
        registerLongRead()
        let overflow: [StreamingDelta] = [.error(AIServiceError.apiError(statusCode: 413, message: "too large"))]
        ai.streamingResponses = [reply(call("a"), call("b"), call("c")), overflow, overflow, reply(text: "ok")]
        let messages = try await makeUseCase().execute(userMessage: "go", conversationHistory: [], serverContext: "")

        #expect(messages.last?.content == "ok")
        let lengths = try (1...3).map { try results(inRequest: $0).values.map(\.count).max() ?? 0 }
        #expect(lengths[1] < lengths[0] * 2 / 3 && lengths[2] < lengths[1] * 2 / 3)
        let last = try results(inRequest: 3)
        #expect(last.keys.sorted() == ["a", "b", "c"])
        #expect(last.values.allSatisfy { $0.contains("FIRST LINE") && $0.hasSuffix("LAST LINE") })
        // 聊天里仍是完整的输出
        #expect(messages.first?.toolOutput?.count == 15_019)
    }

    @Test("缩短到头还是太长：停下来，把错误告诉用户")
    func overflowThatNeverEnds() async throws {
        registerLongRead()
        let overflow: [StreamingDelta] = [.error(AIServiceError.apiError(statusCode: 413, message: "too large"))]
        ai.streamingResponses = [reply(call("a"), call("b"))] + Array(repeating: overflow, count: 20)
        await #expect(throws: AIServiceError.self) {
            try await makeUseCase().execute(userMessage: "go", conversationHistory: [], serverContext: "")
        }
        #expect(ai.callHistory.count < 8)
    }

    @Test("没有可以缩短的内容时，把错误告诉用户")
    func overflowWithNothingToShorten() async throws {
        ai.streamingResponses = [[.error(AIServiceError.apiError(statusCode: 413, message: "too large"))], reply(text: "ok")]
        await #expect(throws: AIServiceError.self) {
            try await makeUseCase().execute(userMessage: "go", conversationHistory: [], serverContext: "")
        }
        #expect(ai.callHistory.count == 1)
    }
}
