/// 文件说明：ToolStepEvent，工具调用执行过程中的变化，供聊天实时显示。
import Foundation

/// ToolStepEvent：
/// 一次调用从排队到执行的过程。它的结果是一条消息，由 `onIntermediateMessage` 交出。
nonisolated enum ToolStepEvent: Sendable {
    /// 模型一次回复里的全部调用，接下来会按顺序处理。
    case planned([ToolCall])
    /// 开始执行。
    case running(ToolCall)
    /// 等待用户批准。
    case awaitingApproval(ToolCall)
    /// 到目前为止的输出。
    case output(callID: String, text: String)
    /// 不再执行，也不会有结果消息。
    case skipped(callID: String)
}
