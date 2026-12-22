/// 文件说明：ContextBudget，计算模型上下文窗口还剩多少空间。
import Foundation

/// ContextBudget：
/// 按实际发送的内容估算：系统提示词、工具定义，加上每条消息发给模型的样子。
nonisolated struct ContextBudget: Sendable {
    let maxTokens: Int
    /// 系统提示词和工具定义占用的部分。
    var fixedTokens: Int = 0

    /// 要给下一次输入和回复留出的空间，不够时就该腾地方了。
    /// 小窗口按比例缩小，否则每次请求都会触发压缩。
    var reserve: Int { min(20_000, maxTokens / 4) }

    func used(by messages: [Message]) -> Int {
        let estimator = TokenEstimator()
        return messages.reduce(fixedTokens) { $0 + estimator.estimateTokens(for: $1) }
    }

    func remaining(after messages: [Message]) -> Int {
        maxTokens - used(by: messages)
    }
}
