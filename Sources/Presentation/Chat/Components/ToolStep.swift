/// 文件说明：ToolStep，聊天里一个工具步骤要显示的全部内容。
import Foundation

/// ToolStep：
/// 进行中的调用、直连代理的调用和已经保存的结果都转换成它，步骤行和详情页只认这一种。
struct ToolStep: Identifiable {
    enum State: Equatable {
        case waiting
        case awaitingApproval
        case running(since: Date)
        /// 旧版本保存的步骤没有记录结束方式，为 nil。
        case finished(ToolOutcome?)
    }

    let id: String
    let call: ToolCall
    let state: State
    /// 没有执行的原因，给用户看的一句话。
    var note: String? = nil
    var output = ""
    /// 结束的时间。
    var date: Date? = nil

    init(_ step: ActiveToolStep) {
        id = step.id
        call = step.call
        output = step.output
        state = switch step.phase {
        case .waiting: .waiting
        case .awaitingApproval: .awaitingApproval
        case .running(let since): .running(since: since)
        }
    }

    /// 直连代理这一轮里的调用。
    init(_ step: AgentToolStep) {
        id = step.id
        call = step.toolCall()
        output = step.savedOutput
        state = switch step.status {
        case .completed, .failed: .finished(step.outcome)
        case .inProgress: .running(since: step.startedAt ?? .now)
        case .pending, nil: .waiting
        }
    }

    /// 不是工具步骤的消息返回 nil。
    init?(_ message: Message) {
        guard let call = message.toolCall else { return nil }
        id = message.id.uuidString
        self.call = call
        date = message.timestamp
        if message.systemMessageType == .commandDenied {
            // 这时的结果文本是写给模型的
            state = .finished(call.outcome ?? ToolOutcome(status: .denied))
            note = message.content
        } else {
            state = .finished(call.outcome)
            output = (message.toolOutput ?? "").strippingANSIEscapes()
        }
    }

    // MARK: - 结果

    var isFailure: Bool {
        if case .finished(let outcome?) = state { outcome.isFailure } else { false }
    }

    /// 命令已经转到后台，这一步只是启动。
    var startedInBackground: Bool {
        guard call.toolName == "execute_ssh_command", case .finished(let outcome?) = state, !outcome.isFailure else { return false }
        return (try? call.decodedArguments())?["background"] as? Bool == true
    }

    /// 结束方式和耗时，例如「退出码 1 · 2.1s」。一切正常时只有耗时。
    var resultText: String {
        guard case .finished(let outcome?) = state else { return "" }
        let label = startedInBackground
            ? String(localized: "In background", bundle: LanguageSettings.currentBundle)
            : Self.label(for: outcome)
        return [label, outcome.duration.map { Self.format($0) }].compactMap { $0 }.joined(separator: " · ")
    }

    private static func label(for outcome: ToolOutcome) -> String? {
        let bundle = LanguageSettings.currentBundle
        return switch outcome.status {
        case .succeeded: nil
        case .failed:
            if let code = outcome.exitCode {
                String(localized: "Exit code \(code)", bundle: bundle)
            } else {
                String(localized: "Failed", bundle: bundle)
            }
        case .timedOut: String(localized: "Timed out", bundle: bundle)
        case .connectionLost: String(localized: "Connection lost", bundle: bundle)
        case .denied: String(localized: "Not approved", bundle: bundle)
        case .blocked: String(localized: "Blocked", bundle: bundle)
        case .notRun: String(localized: "Not run", bundle: bundle)
        case .cancelled: String(localized: "Stopped", bundle: bundle)
        }
    }

    /// 0.4s、3s、12s、3m 05s、1h 02m。
    static func format(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        guard seconds >= 9.95 || seconds == seconds.rounded() else { return String(format: "%.1fs", max(0, seconds)) }
        return switch total {
        case ..<60: "\(total)s"
        case ..<3600: String(format: "%dm %02ds", total / 60, total % 60)
        default: String(format: "%dh %02dm", total / 3600, total % 3600 / 60)
        }
    }

    // MARK: - 行内预览

    /// Preview：步骤行里直接显示的几行输出，以及没有显示的行数。
    struct Preview: Equatable {
        let lines: [String]
        let omitted: Int
        /// 省略的部分在前面。
        var showsEnd = false
    }

    /// 命令显示开头几行；失败、后台任务和进行中的显示末尾几行，那里才有结论。
    /// 读取和搜索类工具的结果是给模型看的，这里只在失败时显示。
    var preview: Preview? {
        let limit: (count: Int, fromEnd: Bool)
        switch state {
        case .waiting, .awaitingApproval: return nil
        case .running: limit = (ActiveToolStep.visibleOutputLines, true)
        case .finished(let outcome):
            if outcome?.isFailure == true {
                limit = (4, true)
            } else if startedInBackground {
                return nil
            } else if call.toolName == PollBackgroundCommandTool.toolName {
                limit = (3, true)
            } else if ToolCallSummary(call).isCommand {
                limit = (3, false)
            } else {
                return nil
            }
        }
        let lines = outputLines
        guard !lines.isEmpty else { return nil }
        // 只多出一行时直接显示，省略提示本身也占一行
        let count = lines.count == limit.count + 1 ? lines.count : limit.count
        return Preview(
            lines: Array(limit.fromEnd ? lines.suffix(count) : lines.prefix(count)),
            omitted: max(0, lines.count - count),
            showsEnd: limit.fromEnd
        )
    }

    /// 去掉首尾空行的输出。
    var outputLines: [String] {
        let text = output.trimmingCharacters(in: .newlines)
        return text.isEmpty ? [] : text.components(separatedBy: "\n")
    }
}
