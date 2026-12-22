/// 文件说明：ToolExecutionResultTests，测试 ToolExecutionResult 的截断策略与基本行为。
import Testing
@testable import ConchTalk
import Foundation

@Suite("ToolExecutionResult Entity")
struct ToolExecutionResultTests {

    // MARK: - 默认值

    @Test("Default isSuccess is true")
    func defaultIsSuccess() {
        let result = ToolExecutionResult(output: "some output")
        #expect(result.isSuccess == true)
        #expect(result.output == "some output")
    }

    // MARK: - 显式赋值

    @Test("Explicit isSuccess false")
    func explicitIsSuccessFalse() {
        let result = ToolExecutionResult(output: "error occurred", isSuccess: false)
        #expect(result.isSuccess == false)
        #expect(result.output == "error occurred")
    }

    // MARK: - 截断策略

    @Test("短输出不截断")
    func shortOutputNotTruncated() {
        let output = String(repeating: "x", count: ToolExecutionResult.maxOutputLength)
        #expect(ToolExecutionResult(output: output).output == output)
    }

    @Test("超限输出保留开头和结尾，并注明省略了多少")
    func longOutputTruncatedWithHeadAndTail() {
        let head = String(repeating: "H", count: ToolExecutionResult.headLength)
        let tail = String(repeating: "T", count: ToolExecutionResult.tailLength)
        let result = ToolExecutionResult(output: head + String(repeating: "M", count: 1_234) + tail)

        let total = head.count + 1_234 + tail.count
        #expect(result.output == head + "\n\n... [1234 chars omitted, \(total) total] ...\n\n" + tail)
    }

    @Test("恰好超限一个字符也触发截断")
    func boundaryTruncation() {
        let result = ToolExecutionResult(output: String(repeating: "B", count: ToolExecutionResult.maxOutputLength + 1))
        #expect(result.output.contains("[1 chars omitted"))
    }

    /// 执行器清理输出后会重建结果。那时再截断一次，省略的字数会变成标记自己的长度。
    @Test("补上结束方式时不会重复截断")
    func finishingDoesNotTruncateAgain() {
        let truncated = ToolExecutionResult(output: String(repeating: "x", count: 100_000))
        let finished = truncated.finished(output: truncated.output, outcome: ToolOutcome(status: .succeeded))
        #expect(finished.output == truncated.output)
        #expect(finished.output.contains("[84000 chars omitted, 100000 total]"))
        #expect(finished.outcome?.status == .succeeded)
    }

    @Test("截断保留头部内容完整性")
    func headContentPreserved() {
        let header = "=== Command Output ===\nLine 1\nLine 2\n"
        let filler = String(repeating: "x\n", count: 10_000)
        let output = header + filler
        let result = ToolExecutionResult(output: output)

        // 头部前缀应完整保留
        #expect(result.output.hasPrefix("=== Command Output ===\nLine 1\nLine 2\n"))
    }

    @Test("截断保留尾部错误信息")
    func tailContentPreserved() {
        let filler = String(repeating: "x\n", count: 10_000)
        let errorTail = "\nERROR: Build failed with 3 errors\nexit code 1\n"
        let output = filler + errorTail
        let result = ToolExecutionResult(output: output)

        // 尾部错误信息应完整保留
        #expect(result.output.hasSuffix(errorTail))
    }
}
