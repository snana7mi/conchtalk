/// 文件说明：ToolExecutionResult，定义工具执行后的标准结果模型。
import Foundation

/// ToolExecutionResult：
/// 统一承载工具输出内容与执行状态，作为工具层返回值在上游传播。
nonisolated struct ToolExecutionResult: Sendable {
    let output: String
    let isSuccess: Bool
    /// 工具自己知道的结束方式（退出码、超时等）。为 nil 时由执行器按 `isSuccess` 和耗时补上。
    let outcome: ToolOutcome?

    /// 工具输出硬上限（字符数）。约 16K 字符 ≈ 4K tokens，多轮 agentic loop 下控制上下文开销。
    static let maxOutputLength = 16_000
    /// 截断时保留的头部字符数（命令结构、表头等开头信息）。
    static let headLength = 5_000
    /// 截断时保留的尾部字符数（错误信息、汇总、最终状态通常在末尾）。
    static let tailLength = 11_000

    /// 初始化工具执行结果。
    /// - Parameters:
    ///   - output: 工具输出文本（超过上限时保留头部 + 尾部，中间部分省略）。
    ///   - isSuccess: 执行是否成功（默认 `true`）。
    ///   - outcome: 工具自己知道的结束方式。
    init(output: String, isSuccess: Bool = true, outcome: ToolOutcome? = nil) {
        if output.count > Self.maxOutputLength {
            let head = String(output.prefix(Self.headLength))
            let tail = String(output.suffix(Self.tailLength))
            let omitted = output.count - Self.headLength - Self.tailLength
            self.output = head + "\n\n... [\(omitted) chars omitted, \(output.count) total] ...\n\n" + tail
        } else {
            self.output = output
        }
        self.isSuccess = isSuccess
        self.outcome = outcome
    }

    private init(finalOutput: String, isSuccess: Bool, outcome: ToolOutcome) {
        output = finalOutput
        self.isSuccess = isSuccess
        self.outcome = outcome
    }

    /// 换成清理过的输出并补上结束方式。输出在创建时已经截断过，再截一次会把省略的字数算错。
    func finished(output: String, outcome: ToolOutcome) -> ToolExecutionResult {
        ToolExecutionResult(finalOutput: output, isSuccess: isSuccess, outcome: outcome)
    }
}
