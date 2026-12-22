/// 文件说明：AgentToolStepTests，验证直连代理的工具调用怎样合并、怎样留在聊天里。
import Testing
import Foundation
@testable import ConchTalk
@preconcurrency import ACPModel

@Suite("AgentToolStep")
struct AgentToolStepTests {
    private let agent = MessageSource.directAgent(agentName: "Claude Code")
    private let start = Date(timeIntervalSince1970: 1_000)

    private func object(_ data: Data?) -> [String: String] {
        data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] } ?? [:]
    }

    private func steps(in events: [AgentStreamEvent]) -> [AgentToolStep] {
        events.compactMap { if case .tool(let step) = $0 { step } else { nil } }
    }

    // MARK: - 合并

    @Test("同一个调用的更新合并成一步，没有给出的部分保持原样")
    func mergesUpdatesOfOneCall() throws {
        var events: [AgentStreamEvent] = []
        events.merge(.tool(AgentToolStep(id: "1", name: "Bash", title: "Run tests", status: .inProgress, input: Data(#"{"command":"npm test"}"#.utf8))), now: start)
        events.merge(.text("Meanwhile"), now: start)
        events.merge(.tool(AgentToolStep(id: "1", status: .failed, output: "1 failed", exitCode: 1)), now: start.addingTimeInterval(8))

        #expect(events.count == 2)
        let step = try #require(steps(in: events).first)
        #expect(step.title == "Run tests" && step.name == "Bash")
        #expect(object(step.input) == ["command": "npm test"])
        #expect(step.output == "1 failed" && step.exitCode == 1)
        #expect(step.outcome == ToolOutcome(status: .failed, exitCode: 1, duration: 8))
    }

    @Test("代理给出的耗时优先于自己测量的")
    func prefersReportedDuration() {
        var events: [AgentStreamEvent] = []
        events.merge(.tool(AgentToolStep(id: "1", name: "execute", status: .inProgress)), now: start)
        events.merge(.tool(AgentToolStep(id: "1", status: .completed, duration: 0.5)), now: start.addingTimeInterval(9))
        #expect(steps(in: events).first?.duration == 0.5)
    }

    @Test("参数分几次给出时逐项合并")
    func mergesInputs() {
        var events: [AgentStreamEvent] = []
        events.merge(.tool(AgentToolStep(id: "1", name: "edit", input: Data(#"{"path":"a","oldText":"x"}"#.utf8))))
        events.merge(.tool(AgentToolStep(id: "1", input: Data(#"{"oldText":"y","newText":"z"}"#.utf8))))
        #expect(object(steps(in: events).first?.input) == ["path": "a", "oldText": "y", "newText": "z"])
    }

    @Test("没见过又没有说明的调用不显示")
    func ignoresUnknownBareUpdates() {
        var events: [AgentStreamEvent] = []
        events.merge(.tool(AgentToolStep(id: "late", status: .completed)))
        #expect(events.isEmpty)
    }

    @Test("连续的文字和思考各自合成一段，计划只保留最新的一份")
    func mergesTextThinkingAndPlan() {
        var events: [AgentStreamEvent] = []
        for event: AgentStreamEvent in [
            .thinking("a"), .thinking("b"), .text("c"), .text("d"),
            .plan([AgentPlanEntry(title: "one", status: "pending")]), .text("e"),
            .plan([AgentPlanEntry(title: "one", status: "completed")]),
        ] { events.merge(event) }
        #expect(events == [
            .thinking("ab"), .text("cd"), .plan([AgentPlanEntry(title: "one", status: "completed")]), .text("e"),
        ])
    }

    // MARK: - 留在聊天里的消息

    @Test("一轮按发生的顺序变成消息，思考跟着它后面的那条")
    func turnBecomesMessagesInOrder() {
        let events: [AgentStreamEvent] = [
            .thinking("plan it"),
            .text("Let me look.\n"),
            .thinking("check"),
            .tool(AgentToolStep(id: "1", name: "Read", title: "Read", status: .completed, input: Data(#"{"file_path":"/a"}"#.utf8), output: "text", duration: 0.2)),
            .plan([AgentPlanEntry(title: "fix", status: "in_progress")]),
            .text("Done."),
        ]
        let messages = events.messages(source: agent, fallback: "Done", now: start)

        #expect(messages.map(\.role) == [.assistant, .command, .command, .assistant])
        #expect(messages.map(\.content) == ["Let me look.", "Read", UpdatePlanTool.toolName, "Done."])
        #expect(messages.map(\.reasoningContent) == ["plan it", "check", nil, nil])
        #expect(messages.allSatisfy { $0.source == agent })
        #expect(messages[1].toolOutput == "text")
        #expect(messages[1].toolCall?.outcome == ToolOutcome(status: .succeeded, duration: 0.2))
        #expect(messages[2].toolCall.flatMap { AgentPlanUpdate.from(toolCall: $0) }?.entries == [AgentPlanEntry(title: "fix", status: "in_progress")])
        // 聊天记录按时间排序，时间必须依次增加
        #expect(zip(messages, messages.dropFirst()).allSatisfy { $0.timestamp < $1.timestamp })
        // 不能超过现在，否则紧接着的断线提示会排到这一轮中间
        #expect(messages.last?.timestamp == start)
    }

    @Test("代理没说话时用默认的一句话收尾，说过话就不加")
    func fallbackOnlyWhenSilent() {
        let tool = AgentStreamEvent.tool(AgentToolStep(id: "1", name: "Bash", status: .completed))
        #expect([tool].messages(source: agent, fallback: "Done").map(\.content) == ["Bash", "Done"])
        #expect([.text("Hi"), tool].messages(source: agent, fallback: "Done").count == 2)
        #expect([AgentStreamEvent]().messages(source: agent).isEmpty)
        #expect([AgentStreamEvent.thinking("hm")].messages(source: agent).first?.reasoningContent == "hm")
    }

    @Test("中途停下时，没有结果的调用标明原因，已经结束的不变")
    func unfinishedCallsSayWhy() {
        let events: [AgentStreamEvent] = [
            .tool(AgentToolStep(id: "1", name: "Bash", status: .completed)),
            .tool(AgentToolStep(id: "2", name: "Bash", status: .inProgress)),
        ]
        #expect(events.messages(source: agent, unfinished: .cancelled).map { $0.toolCall?.outcome?.status } == [.succeeded, .cancelled])
        #expect(events.messages(source: agent).map { $0.toolCall?.outcome?.status } == [.succeeded, nil])
    }

    @Test("很长的参数和输出缩短后再保存，参数仍是合法的 JSON")
    func savesShortenedContent() throws {
        let long = String(repeating: "x", count: 100_000)
        let input = try JSONSerialization.data(withJSONObject: ["file_path": "/a", "content": long, "edits": [["new_string": long]]])
        let step = AgentToolStep(id: "1", name: "Write", status: .completed, input: input, output: long)
        let message = try #require([AgentStreamEvent.tool(step)].messages(source: agent).first)
        let arguments = try #require(try message.toolCall?.decodedArguments())
        #expect(arguments["file_path"] as? String == "/a")
        #expect((message.toolCall?.argumentsJSON.count ?? .max) < 40_000)
        #expect((message.toolOutput?.count ?? .max) < 17_000)
    }

    // MARK: - 不进入 ConchTalk 自己的历史

    @Test("直连代理的步骤不发给 ConchTalk 的模型，它说的话保留")
    func stepsStayOutOfTheModelHistory() throws {
        let turn = [AgentStreamEvent.text("Fixed it."), .tool(AgentToolStep(id: "1", name: "Bash", status: .completed, output: "secret output"))]
            .messages(source: agent)
        let own = TestFixtures.makeMessage(role: .command, toolCall: TestFixtures.makeToolCall(id: "own"), toolOutput: "own output")
        let history = [TestFixtures.makeMessage(role: .user, content: "hi")] + turn + [own]

        let data = try JSONSerialization.data(withJSONObject: MessageBuilder.build(from: history))
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("Fixed it.") && text.contains("own output"))
        #expect(!text.contains("secret output"))
    }

    @Test("以代理的步骤结尾也能保存操作手册")
    func runbookIgnoresAgentSteps() {
        let messages = [TestFixtures.makeMessage(role: .user, content: "fix it", source: agent)]
            + [AgentStreamEvent.text("Fixed."), .tool(AgentToolStep(id: "1", name: "Bash", status: .completed))].messages(source: agent)
        guard case .success = RunbookExtractor.extract(messages: messages) else {
            Issue.record("Expected a runbook")
            return
        }
    }
}

// MARK: - 各代理的事件

@Suite("代理工具事件的转换")
struct AgentToolEventTranslationTests {
    private func step(_ update: SessionUpdate?) throws -> AgentToolStep {
        guard let update, case .tool(let step)? = AgentStreamEvent.from(update) else {
            throw TestSessionError(message: "Expected a tool event")
        }
        return step
    }

    private func arguments(_ step: AgentToolStep) throws -> [String: Any] {
        try step.toolCall().decodedArguments()
    }

    // MARK: Claude Code

    @Test("Claude Code：保留工具名、说明和完整参数，结果和失败对应到同一个调用")
    func claudeToolUseAndResult() throws {
        let use = ClaudeContentBlock.toolUse(id: "toolu_1", name: "Bash", input: ["command": .string("npm test"), "description": .string("Run tests"), "timeout": .number(120000)])
        let started = try step(ClaudeCodeMessageTranslator.translateContentBlock(use))
        #expect(started.id == "toolu_1" && started.name == "Bash" && started.title == "Run tests")
        #expect(started.status == .inProgress)
        #expect(try arguments(started)["command"] as? String == "npm test")
        #expect(try arguments(started)["timeout"] as? Int == 120000)

        let json = Data(#"{"type":"tool_result","tool_use_id":"toolu_1","content":"1 failed","is_error":true}"#.utf8)
        let failed = try step(ClaudeCodeMessageTranslator.translateToolResult(JSONDecoder().decode(ClaudeToolResultContent.self, from: json)))
        #expect(failed.id == "toolu_1" && failed.status == .failed && failed.output == "1 failed")
        // 结果里没有标题，合并时不能把原来的覆盖掉
        #expect(failed.title == nil && failed.name == nil)
    }

    @Test("Claude Code：结果是内容块数组时取出文本，不丢掉整条消息")
    func claudeResultBlocks() throws {
        let json = Data(#"{"type":"user","session_id":"s","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t","content":[{"type":"text","text":"a"},{"type":"image","source":{}},{"type":"text","text":"b"}]}]}}"#.utf8)
        guard case .user(let user) = try JSONDecoder().decode(ClaudeCodeMessage.self, from: json) else {
            Issue.record("Expected a user message")
            return
        }
        let result = try #require(user.message?.content?.first)
        #expect(result.content == "a\nb" && !result.isError)
    }

    @Test("Claude Code：TodoWrite 显示成计划清单")
    func claudeTodosBecomeAPlan() {
        let use = ClaudeContentBlock.toolUse(id: "t", name: "TodoWrite", input: ["todos": .array([
            .object(["content": .string("Fix"), "status": .string("completed")]),
            .object(["content": .string("Test"), "status": .string("in_progress")]),
        ])])
        #expect(AgentStreamEvent.from(ClaudeCodeMessageTranslator.translateContentBlock(use)) == .plan([
            AgentPlanEntry(title: "Fix", status: "completed"), AgentPlanEntry(title: "Test", status: "in_progress"),
        ]))
    }

    // MARK: Codex

    private func codexItem(_ json: String) throws -> CodexItem {
        try JSONDecoder().decode(CodexItem.self, from: Data(json.utf8))
    }

    @Test("Codex：命令带退出码、耗时和输出，失败和拒绝都算失败")
    func codexCommand() throws {
        let item = try codexItem(#"{"type":"commandExecution","id":"c1","command":"cargo test","cwd":"/w","status":"failed","commandActions":[],"aggregatedOutput":"boom","exitCode":101,"durationMs":2500}"#)
        let started = try step(CodexMessageTranslator.translateItemStarted(item))
        #expect(started.status == .inProgress && started.title == "cargo test")
        let done = try step(CodexMessageTranslator.translateItemCompleted(item))
        #expect(done.outcome == ToolOutcome(status: .failed, exitCode: 101, duration: 2.5))
        #expect(done.output == "boom")
        #expect(try arguments(done)["command"] as? String == "cargo test")

        let declined = try codexItem(#"{"type":"commandExecution","id":"c2","command":"rm x","status":"declined"}"#)
        #expect(try step(CodexMessageTranslator.translateItemCompleted(declined)).status == .failed)
    }

    @Test("Codex：文件改动带路径和 diff")
    func codexFileChange() throws {
        let item = try codexItem(#"{"type":"fileChange","id":"f1","status":"completed","changes":[{"path":"a.rs","kind":{"type":"update","move_path":null},"diff":"@@\n-old\n+new\n"}]}"#)
        let done = try step(CodexMessageTranslator.translateItemCompleted(item))
        let files = try #require(try arguments(done)["changes"] as? [[String: Any]])
        #expect(files.first?["path"] as? String == "a.rs" && files.first?["kind"] as? String == "update")
    }

    @Test("Codex：MCP 工具显示服务和工具名、参数、结果或错误")
    func codexMCPTool() throws {
        let ok = try step(CodexMessageTranslator.translateItemCompleted(codexItem(
            #"{"type":"mcpToolCall","id":"m1","server":"github","tool":"search","status":"completed","arguments":{"q":"bug"},"result":{"content":[{"type":"text","text":"found"}]},"durationMs":40}"#
        )))
        #expect(ok.title == "github / search" && ok.name == "search" && ok.output == "found")
        #expect(try arguments(ok)["q"] as? String == "bug")
        let failed = try step(CodexMessageTranslator.translateItemCompleted(codexItem(
            #"{"type":"mcpToolCall","id":"m2","server":"s","tool":"t","status":"failed","arguments":{},"error":{"message":"no access"}}"#
        )))
        #expect(failed.status == .failed && failed.output == "no access")
    }

    @Test("Codex：同名字段结构不同时只丢掉这个字段")
    func codexItemsWithOtherShapes() throws {
        #expect(try codexItem(#"{"type":"imageGeneration","id":"i","status":"completed","result":"base64"}"#).status == "completed")
        #expect(try codexItem(#"{"type":"reasoning","id":"r","summary":["s"],"content":["thought"]}"#).id == "r")
        #expect(try codexItem(#"{"type":"agentMessage","id":"m","text":"hi","phase":"final_answer","status":{"x":1}}"#).text == "hi")
    }

    // MARK: 其他 ACP 代理

    @Test("ACP：diff 里的改动、位置里的路径和内容里的文本都显示出来")
    func acpContent() throws {
        let edit = try step(.toolCall(ToolCallUpdate(
            toolCallId: "1", status: .completed, title: "Edit a.ts", kind: .edit,
            content: [.diff(ToolCallDiff(path: "/w/a.ts", oldText: "x", newText: "y")), .content(.text(TextContent(text: "ok")))]
        )))
        #expect(try arguments(edit) as? [String: String] == ["path": "/w/a.ts", "oldText": "x", "newText": "y"])
        #expect(edit.output == "ok" && edit.name == "edit")

        let read = try step(.toolCall(ToolCallUpdate(
            toolCallId: "2", status: .pending, title: "Read b.ts", kind: .read, locations: [ToolLocation(path: "/w/b.ts")]
        )))
        #expect(try arguments(read)["path"] as? String == "/w/b.ts")
        #expect(read.status == .pending && read.outcome == nil)
    }

    @Test("ACP：没有文本内容时从原始输出里取输出和退出码")
    func acpRawOutput() throws {
        let update = try step(.toolCallUpdate(ToolCallUpdateDetails(
            toolCallId: "1", status: .completed, rawOutput: AnyCodable(["output": "hello", "exitCode": 0] as [String: any Sendable])
        )))
        #expect(update.output == "hello" && update.exitCode == 0)
        #expect(update.title == nil)
        let plain = try step(.toolCallUpdate(ToolCallUpdateDetails(toolCallId: "1", status: .completed, rawOutput: AnyCodable("text"))))
        #expect(plain.output == "text")
    }
}
