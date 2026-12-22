/// 文件说明：RemoteCommandResult，一条远端命令的完整执行结果。
import Foundation

/// RemoteCommandResult：
/// 退出码非 0、超时和中途断线都算结果而不是异常，已经收到的输出不会丢。
nonisolated struct RemoteCommandResult: Sendable, Equatable {
    enum Ending: Sendable, Equatable {
        /// 命令自己结束。服务器没有报告退出码时为 nil。
        case exited(Int?)
        /// 被信号结束，例如内存不足时被系统杀掉。
        case killed(signal: String)
        /// 到了时限。`stopped` 表示服务器已确认结束了该命令。
        case timedOut(stopped: Bool)
        /// 没等到退出码连接就断了，不知道服务器上执行到哪一步。
        case connectionLost
    }

    /// 标准输出与标准错误，按到达顺序排列。
    var output: String
    var ending: Ending
    /// 从发出命令到结束的秒数。
    var duration: TimeInterval
}
