/// 文件说明：ToolResultText，把一次工具调用的结果写成发给模型的文本。
import Foundation

/// ToolResultText：
/// 聊天里显示的是工具的原始输出，退出码和耗时单独显示；模型只能看到文本，所以在这里补上。
nonisolated enum ToolResultText {
    /// 用户拒绝之后交给模型的说明。
    static let denied = "DENIED: The user denied this call, so it was not run. Do not retry it or reach the same effect another way. Say briefly what cannot be done without it, or ask how to proceed."
    /// 审批没有人回应时交给模型的说明。
    static let unanswered = "NOT RUN: Nobody answered the approval request in time, so this was not run. The user has probably stepped away. Say what is waiting for their approval, so they can tell you to go on when they are back."

    static func text(for message: Message) -> String {
        if let settled = message.resultForModel { return settled }
        let output = message.toolOutput ?? ""
        guard let outcome = message.toolCall?.outcome else {
            // 旧版本没有保存结束方式；拒绝消息也没有输出。
            if output.isEmpty, message.systemMessageType == .commandDenied { return denied }
            return ToolResultContextPolicy.headTail(output)
        }
        let body = output.isEmpty ? "(no output)" : ToolResultContextPolicy.headTail(output)
        guard let summary = summary(of: outcome) else { return body }
        return "[\(summary)]\n\(body)"
    }

    /// 退出码、耗时和异常结束的说明。输出本身已经讲清楚时返回 nil。
    static func summary(of outcome: ToolOutcome) -> String? {
        let time = outcome.duration.map(format)
        switch outcome.status {
        case .succeeded, .failed:
            guard let exitCode = outcome.exitCode else { return nil }
            return ["exit code \(exitCode)", time].compactMap { $0 }.joined(separator: ", ")
        case .timedOut:
            return "timed out" + (time.map { " after \($0)" } ?? "")
        case .connectionLost:
            return "connection lost" + (time.map { " after \($0)" } ?? "")
                + "; the command may or may not have finished, so check the current state before running it again"
        case .cancelled:
            return "stopped by the user" + (time.map { " after \($0)" } ?? "") + "; it may have partly run"
        case .denied, .blocked, .notRun:
            return nil
        }
    }

    private static func format(_ duration: TimeInterval) -> String {
        String(format: duration < 100 ? "%.1f s" : "%.0f s", duration)
    }
}
