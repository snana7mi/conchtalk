/// 文件说明：ToolOutcome，一次工具调用的结束方式、退出码与耗时。
import Foundation

/// ToolOutcome：
/// 与工具输出分开保存，聊天里的步骤状态和发给模型的说明都从这里生成。
nonisolated struct ToolOutcome: Codable, Sendable, Equatable {
    enum Status: String, Codable, Sendable {
        case succeeded
        case failed
        /// 到时被结束。
        case timedOut
        /// 没等到退出码连接就断了，不知道服务器上执行到哪一步。
        case connectionLost
        /// 用户没有批准，没有执行。
        case denied
        /// 命中安全策略，没有执行。
        case blocked
        /// 前一步出了状况，没有轮到它执行。
        case notRun
        /// 执行途中被用户停止。
        case cancelled
    }

    var status: Status
    /// 远端命令的退出码。其他工具，或服务器没有报告退出码时为 nil。
    var exitCode: Int? = nil
    /// 执行耗时（秒），不含等待审批的时间。没有执行时为 nil。
    var duration: TimeInterval? = nil

    /// 是否需要在界面和上下文里按「没有成功」处理。
    var isFailure: Bool { status != .succeeded }
}
