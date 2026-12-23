/// 文件说明：MessageBuilderDecayTests，验证旧工具结果在新一轮开始时的衰减逻辑。
import Foundation
import Testing
@testable import ConchTalk

@Suite("MessageBuilder Decay")
struct MessageBuilderDecayTests {

    /// 一条工具结果，后面又过了 `turnsAfter` 轮对话。用户刚发的新消息不在历史里。
    private func settledText(
        toolName: String = "execute_ssh_command",
        output: String,
        outcome: ToolOutcome? = nil,
        turnsAfter: Int
    ) -> String? {
        var call = TestFixtures.makeToolCall(toolName: toolName)
        call.outcome = outcome
        var history = [TestFixtures.makeMessage(role: .command, content: "", toolCall: call, toolOutput: output)]
        for _ in 0..<turnsAfter {
            history.append(TestFixtures.makeMessage(role: .user, content: "next"))
            history.append(TestFixtures.makeMessage(role: .assistant, content: "ok"))
        }
        let built = MessageBuilder.build(from: ToolResultContextPolicy.settled(history))
        return built.first { $0["role"] as? String == "tool" }?["content"] as? String
    }

    @Test("成功的结果保留 5 轮，之后只留一行")
    func succeededResults() {
        let output = "total 42\ndrwxr-xr-x 2 root root 4096 Jan 1 00:00 ."
        #expect(settledText(toolName: "glob", output: output, turnsAfter: 4) == output)
        #expect(settledText(toolName: "glob", output: output, turnsAfter: 5) == "[Earlier glob call succeeded; output omitted.]")
    }

    @Test("失败的结果保留 3 轮，之后留下退出码和第一行")
    func failedResults() {
        let output = "Error: connection refused\nRetry later"
        #expect(settledText(output: output, turnsAfter: 2) == output)
        #expect(settledText(output: output, turnsAfter: 3)
            == "[Earlier execute_ssh_command call failed; output omitted.] Error: connection refused")

        let outcome = ToolOutcome(status: .failed, exitCode: 2, duration: 0.5)
        #expect(settledText(output: "no such unit", outcome: outcome, turnsAfter: 3)
            == "[Earlier execute_ssh_command call failed; output omitted.] exit code 2, 0.5 s: no such unit")
    }

    @Test("有退出码时按退出码判断成败，不看输出里的字样")
    func outcomeDecidesFailure() {
        let outcome = ToolOutcome(status: .succeeded, exitCode: 0, duration: 0.1)
        #expect(settledText(output: "error: 0 found", outcome: outcome, turnsAfter: 4)?.contains("error: 0 found") == true)
    }

    @Test("同一轮里不会再变：已经定下的内容原样发送")
    func settledOnce() {
        let call = TestFixtures.makeToolCall()
        let history = [
            Message(role: .user, content: "go"),
            Message(role: .command, content: "", toolCall: call, toolOutput: "result"),
        ]
        var settled = ToolResultContextPolicy.settled(history)
        let before = MessageBuilder.build(from: settled)[2]["content"] as? String
        for _ in 0..<10 { settled.append(Message(role: .command, content: "", toolCall: call, toolOutput: "more")) }
        #expect(MessageBuilder.build(from: settled)[2]["content"] as? String == before)
    }

    @Test("旧版本里被拒绝的调用没有保存结果，隔多少轮都不能说成执行过", arguments: [1, 4, 6, 12])
    func deniedCallFromEarlierVersion(turnsAfter: Int) {
        var history = [
            TestFixtures.makeMessage(role: .user, content: "Delete it"),
            Message(role: .system, content: "已拒绝", toolCall: TestFixtures.makeToolCall(), systemMessageType: .commandDenied),
        ]
        for turn in 0..<turnsAfter {
            history.append(TestFixtures.makeMessage(role: .assistant, content: "a\(turn)"))
            if turn < turnsAfter - 1 { history.append(TestFixtures.makeMessage(role: .user, content: "q\(turn)")) }
        }
        let text = ToolResultText.text(for: ToolResultContextPolicy.settled(history)[1])
        #expect(text.contains("The user denied this call, so it was not run."))
        #expect(!text.contains("succeeded"))
    }

    @Test("旧版本的拒绝提示保留 2 轮，之后移除")
    func deniedNotice() {
        func isKept(turnsAfter: Int) -> Bool {
            var history = [TestFixtures.makeMessage(role: .system, content: "Command denied", systemMessageType: .commandDenied)]
            for _ in 0..<turnsAfter {
                history.append(TestFixtures.makeMessage(role: .user, content: "next"))
                history.append(TestFixtures.makeMessage(role: .assistant, content: "ok"))
            }
            return MessageBuilder.build(from: ToolResultContextPolicy.settled(history))
                .contains { ($0["content"] as? String)?.contains("denied") == true }
        }
        #expect(isKept(turnsAfter: 1))
        #expect(!isKept(turnsAfter: 2))
    }
}
