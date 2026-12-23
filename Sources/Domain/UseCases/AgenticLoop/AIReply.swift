/// 文件说明：AIReply，模型一次回复的完整内容。
import Foundation

/// AIReply：
/// 模型可能先说一句话再调用工具，也可能一次调用好几个工具，三部分都可能为空。
nonisolated struct AIReply: Sendable {
    var text: String = ""
    var reasoning: String? = nil
    var toolCalls: [ToolCall] = []
}
