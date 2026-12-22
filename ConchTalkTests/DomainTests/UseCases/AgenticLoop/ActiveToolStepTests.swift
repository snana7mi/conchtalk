/// 文件说明：ActiveToolStepTests，验证进行中的工具步骤怎样随事件变化。
import Testing
import Foundation
@testable import ConchTalk

@Suite("ActiveToolStep")
struct ActiveToolStepTests {
    private func call(_ id: String) -> ToolCall { TestFixtures.makeToolCall(id: id) }

    @Test("收到计划后按顺序排队，新的计划替换旧的")
    func plannedReplacesEverything() {
        var steps: [ActiveToolStep] = []
        steps.apply(.planned([call("a"), call("b")]))
        #expect(steps.map(\.id) == ["a", "b"])
        #expect(steps.allSatisfy { $0.phase == .waiting })

        steps.apply(.planned([call("c")]))
        #expect(steps.map(\.id) == ["c"])
    }

    @Test("等待批准、开始执行、输出、结束依次反映到对应的步骤")
    func followsOneCall() {
        let now = Date(timeIntervalSince1970: 1_000)
        var steps: [ActiveToolStep] = []
        steps.apply(.planned([call("a"), call("b")]))

        steps.apply(.awaitingApproval(call("b")))
        #expect(steps.map(\.phase) == [.waiting, .awaitingApproval])

        steps.apply(.running(call("b")), now: now)
        #expect(steps[1].phase == .running(since: now))

        steps.apply(.output(callID: "b", text: "one\ntwo\n"))
        #expect(steps[1].output == "one\ntwo")
        #expect(steps[0].output.isEmpty)

        steps.remove(callID: "b")
        #expect(steps.map(\.id) == ["a"])

        steps.apply(.skipped(callID: "a"))
        #expect(steps.isEmpty)
    }

    @Test("没有出现在计划里的调用开始执行时补上一步，未知调用的输出忽略")
    func handlesUnplannedCalls() {
        var steps: [ActiveToolStep] = []
        steps.apply(.output(callID: "x", text: "lost"))
        #expect(steps.isEmpty)

        steps.apply(.running(call("x")))
        #expect(steps.map(\.id) == ["x"])
    }

    @Test("实时输出只留末尾几行")
    func keepsOnlyTheLastLines() {
        var steps: [ActiveToolStep] = []
        steps.apply(.planned([call("a")]))
        steps.apply(.output(callID: "a", text: (1...100).map(String.init).joined(separator: "\n")))
        #expect(steps[0].output == "93\n94\n95\n96\n97\n98\n99\n100")
    }

    @Test("取最后几行时报告前面省略了多少行")
    func lastLinesCountsWhatItLeavesOut() {
        #expect("a\nb\nc".lastLines(2) == ("b\nc", 1))
        #expect("\n\na\n\nb\n\n".lastLines(5) == ("a\n\nb", 0))
        #expect("".lastLines(3) == ("", 0))
    }
}
