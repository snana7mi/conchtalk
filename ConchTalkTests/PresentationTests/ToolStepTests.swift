/// 文件说明：ToolStepTests，验证步骤行显示的状态、结果和预览。
import Testing
import Foundation
@testable import ConchTalk

@Suite("ToolStep")
@MainActor
struct ToolStepTests {
    private func step(
        _ outcome: ToolOutcome?,
        _ tool: String = "execute_ssh_command",
        _ arguments: [String: Any] = ["command": "ls"],
        output: String = ""
    ) throws -> ToolStep {
        var call = TestFixtures.makeToolCall(toolName: tool, arguments: arguments)
        call.outcome = outcome
        return try #require(ToolStep(TestFixtures.makeMessage(role: .command, toolCall: call, toolOutput: output)))
    }

    private func lines(_ range: ClosedRange<Int>) -> String { range.map(String.init).joined(separator: "\n") }

    private func localized(_ key: String.LocalizationValue) -> String {
        String(localized: key, bundle: LanguageSettings.currentBundle)
    }

    @Test("耗时的写法", arguments: [
        (0.04, "0.0s"), (0.42, "0.4s"), (3, "3s"), (9.96, "10s"), (12.4, "12s"), (59.6, "1m 00s"), (185, "3m 05s"), (3725, "1h 02m"), (-1, "0s"),
    ])
    func formatsDuration(seconds: Double, text: String) {
        #expect(ToolStep.format(seconds) == text)
    }

    @Test("结果写明结束方式和耗时，一切正常时只有耗时")
    func describesTheResult() throws {
        #expect(try step(ToolOutcome(status: .succeeded, exitCode: 0, duration: 1.5)).resultText == "1.5s")
        #expect(try step(ToolOutcome(status: .failed, exitCode: 2, duration: 3)).resultText == localized("Exit code \(2)") + " · 3s")
        #expect(try step(ToolOutcome(status: .failed)).resultText == localized("Failed"))
        #expect(try step(ToolOutcome(status: .timedOut, duration: 120)).resultText == localized("Timed out") + " · 2m 00s")
        #expect(try step(nil).resultText.isEmpty)
    }

    @Test("转到后台的命令说明还在运行，不显示启动时的输出")
    func backgroundLaunch() throws {
        let started = try step(ToolOutcome(status: .succeeded), "execute_ssh_command", ["command": "x", "background": true], output: "Started")
        #expect(started.startedInBackground)
        #expect(started.resultText == localized("In background"))
        #expect(started.preview == nil)

        let failed = try step(ToolOutcome(status: .failed), "execute_ssh_command", ["command": "x", "background": true], output: "no space")
        #expect(!failed.startedInBackground)
        #expect(failed.preview?.lines == ["no space"])
    }

    @Test("成功的命令显示开头三行，失败时显示末尾四行")
    func previewsCommandOutput() throws {
        let ok = try #require(try step(ToolOutcome(status: .succeeded), output: lines(1...10)).preview)
        #expect(ok.lines == ["1", "2", "3"])
        #expect(ok.omitted == 7 && !ok.showsEnd)

        let failed = try #require(try step(ToolOutcome(status: .failed, exitCode: 1), output: lines(1...10)).preview)
        #expect(failed.lines == ["7", "8", "9", "10"])
        #expect(failed.omitted == 6 && failed.showsEnd)
    }

    @Test("只多出一行时直接显示，不提示省略")
    func showsTheOnlyExtraLine() throws {
        let preview = try #require(try step(ToolOutcome(status: .succeeded), output: lines(1...4)).preview)
        #expect(preview.lines.count == 4 && preview.omitted == 0)
    }

    @Test("读取类工具的内容只在失败时显示")
    func hidesWhatWasReadForTheModel() throws {
        #expect(try step(ToolOutcome(status: .succeeded), "read_file", ["path": "/a"], output: "content").preview == nil)
        #expect(try step(ToolOutcome(status: .failed), "read_file", ["path": "/a"], output: "No such file").preview?.lines == ["No such file"])
        #expect(try step(ToolOutcome(status: .succeeded), output: "\n\n").preview == nil)
    }

    @Test("被拒绝的步骤显示原因，不显示写给模型的文本")
    func refusedStepShowsTheReason() throws {
        var call = TestFixtures.makeToolCall()
        call.outcome = ToolOutcome(status: .denied)
        let message = TestFixtures.makeMessage(
            role: .system, content: "你拒绝了这一步", toolCall: call, toolOutput: "The user denied this.", systemMessageType: .commandDenied
        )
        let step = try #require(ToolStep(message))
        #expect(step.note == "你拒绝了这一步")
        #expect(step.output.isEmpty)
        #expect(step.resultText == localized("Not approved"))
        #expect(step.isFailure)
    }

    @Test("旧版本保存的步骤没有结束方式，照样显示输出")
    func oldMessagesStillShowOutput() throws {
        let old = try step(nil, output: "\u{1B}[32mok\u{1B}[0m")
        #expect(!old.isFailure)
        #expect(old.preview?.lines == ["ok"])
    }

    @Test("进行中的步骤带着开始时间和实时输出")
    func activeSteps() {
        let since = Date(timeIntervalSince1970: 5)
        let running = ToolStep(ActiveToolStep(call: TestFixtures.makeToolCall(id: "a"), phase: .running(since: since), output: "building"))
        #expect(running.state == .running(since: since))
        #expect(running.preview?.lines == ["building"])
        #expect(ToolStep(ActiveToolStep(call: TestFixtures.makeToolCall(id: "a"))).preview == nil)
    }

    @Test("普通消息不是步骤")
    func plainMessagesAreNotSteps() {
        #expect(ToolStep(TestFixtures.makeMessage(role: .assistant, content: "hi")) == nil)
    }
}
