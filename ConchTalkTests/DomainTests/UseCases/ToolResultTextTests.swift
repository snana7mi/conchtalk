/// 文件说明：ToolResultTextTests，验证工具结果写给模型的样子。
import Foundation
import Testing
@testable import ConchTalk

@Suite("ToolResultText")
struct ToolResultTextTests {
    private func text(_ output: String?, _ outcome: ToolOutcome?) -> String {
        var call = TestFixtures.makeToolCall()
        call.outcome = outcome
        return ToolResultText.text(for: Message(role: .command, content: "", toolCall: call, toolOutput: output))
    }

    @Test("退出码和耗时写在输出前面")
    func exitCode() {
        #expect(text("done", ToolOutcome(status: .succeeded, exitCode: 0, duration: 0.84)) == "[exit code 0, 0.8 s]\ndone")
        #expect(text("", ToolOutcome(status: .failed, exitCode: 1, duration: 130.4)) == "[exit code 1, 130 s]\n(no output)")
        // 没有退出码的工具不加说明
        #expect(text("content", ToolOutcome(status: .succeeded, duration: 0.1)) == "content")
    }

    @Test("没有正常结束时说明状态不确定")
    func abnormalEndings() {
        #expect(text("part", ToolOutcome(status: .timedOut, duration: 30)).hasPrefix("[timed out after 30.0 s]"))
        #expect(text("part", ToolOutcome(status: .connectionLost, duration: 2)).contains("may or may not have finished"))
        #expect(text("part", ToolOutcome(status: .cancelled, duration: 2)).contains("may have partly run"))
    }

    @Test("拒绝、没有执行的说明原样交出")
    func notRun() {
        #expect(text(ToolResultText.denied, ToolOutcome(status: .denied)) == ToolResultText.denied)
        #expect(text("NOT RUN: x", ToolOutcome(status: .notRun)) == "NOT RUN: x")
    }

    @Test("旧版本保存的消息没有结束方式")
    func legacyMessages() {
        #expect(text("plain", nil) == "plain")
        let denied = Message(role: .system, content: "拒绝", toolCall: TestFixtures.makeToolCall(), systemMessageType: .commandDenied)
        #expect(ToolResultText.text(for: denied) == ToolResultText.denied)
    }

    @Test("结束方式随调用一起保存，旧数据没有这个字段也能读")
    func persistence() throws {
        let call = TestFixtures.makeToolCall().finished(ToolOutcome(status: .failed, exitCode: 3, duration: 1.5))
        let restored = try JSONDecoder().decode(ToolCall.self, from: JSONEncoder().encode(call))
        #expect(restored.outcome == call.outcome)

        let legacy = #"{"id":"a","toolName":"glob","argumentsJSON":"e30=","explanation":"x"}"#
        #expect(try JSONDecoder().decode(ToolCall.self, from: Data(legacy.utf8)).outcome == nil)
    }
}
