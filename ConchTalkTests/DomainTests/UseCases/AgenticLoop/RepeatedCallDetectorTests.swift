/// 文件说明：RepeatedCallDetectorTests，验证原地打转的判断。
import Testing
@testable import ConchTalk

@Suite("RepeatedCallDetector")
struct RepeatedCallDetectorTests {
    private func call(_ name: String = "read_file", _ arguments: [String: Any] = ["path": "/a"]) -> ToolCall {
        TestFixtures.makeToolCall(toolName: name, arguments: arguments)
    }

    @Test("调用和结果都相同才累计；说明文字不算")
    func countsIdenticalCalls() {
        var detector = RepeatedCallDetector()
        #expect(detector.record(call(), output: "x", changedState: false) == 1)
        #expect(detector.record(call("read_file", ["explanation": "again", "path": "/a"]), output: "x", changedState: false) == 2)
        #expect(detector.record(call(), output: "y", changedState: false) == 1)
        #expect(detector.record(call("read_file", ["path": "/b"]), output: "x", changedState: false) == 1)
        #expect(detector.record(call(), output: "x", changedState: false) == 3)
    }

    @Test("改动服务器之后重新计数")
    func resetsAfterChange() {
        var detector = RepeatedCallDetector()
        for _ in 0..<3 { _ = detector.record(call(), output: "x", changedState: false) }
        #expect(detector.record(call("write_file"), output: "ok", changedState: true) == 1)
        #expect(detector.record(call(), output: "x", changedState: false) == 1)
    }

    @Test("查询后台命令不算重复")
    func pollingIsExempt() {
        var detector = RepeatedCallDetector()
        for _ in 0..<10 {
            #expect(detector.record(call(PollBackgroundCommandTool.toolName), output: "running", changedState: false) == 1)
        }
    }
}
