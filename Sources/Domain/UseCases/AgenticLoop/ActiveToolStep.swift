/// 文件说明：ActiveToolStep，正在处理的工具调用，供聊天实时显示。
import Foundation

/// ActiveToolStep：
/// 模型一次回复里还没有结果的一个调用。有了结果就变成一条消息，从这里移除。
nonisolated struct ActiveToolStep: Identifiable, Sendable {
    enum Phase: Sendable, Equatable {
        /// 排在前面的调用之后。
        case waiting
        case awaitingApproval
        case running(since: Date)
    }

    let call: ToolCall
    var phase: Phase = .waiting
    /// 到目前为止的输出，只留末尾几行。
    var output = ""

    var id: String { call.id }

    /// 界面上最多显示的实时输出行数。
    static let visibleOutputLines = 8
}

nonisolated extension [ActiveToolStep] {
    mutating func apply(_ event: ToolStepEvent, now: Date = .now) {
        switch event {
        case .planned(let calls):
            self = calls.map { ActiveToolStep(call: $0) }
        case .running(let call):
            update(call) { $0.phase = .running(since: now) }
        case .awaitingApproval(let call):
            update(call) { $0.phase = .awaitingApproval }
        case .output(let callID, let text):
            guard let index = firstIndex(where: { $0.id == callID }) else { return }
            self[index].output = text.lastLines(ActiveToolStep.visibleOutputLines).text
        case .skipped(let callID):
            remove(callID: callID)
        }
    }

    mutating func remove(callID: String) {
        removeAll { $0.id == callID }
    }

    private mutating func update(_ call: ToolCall, _ change: (inout ActiveToolStep) -> Void) {
        if let index = firstIndex(where: { $0.id == call.id }) {
            change(&self[index])
        } else {
            var step = ActiveToolStep(call: call)
            change(&step)
            append(step)
        }
    }
}

nonisolated extension String {
    /// 去掉首尾空行后的最后几行，以及前面还有多少行没有包含进来。
    func lastLines(_ count: Int) -> (text: String, omitted: Int) {
        let lines = trimmingCharacters(in: .newlines).split(separator: "\n", omittingEmptySubsequences: false)
        return (lines.suffix(count).joined(separator: "\n"), max(0, lines.count - count))
    }
}
