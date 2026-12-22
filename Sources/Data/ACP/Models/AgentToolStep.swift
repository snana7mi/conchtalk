/// 文件说明：AgentToolStep，直连代理的一次工具调用。
import Foundation

/// AgentToolStep：
/// 代理会多次更新同一个调用，每次只带有变化的部分，按 `id` 合并。
/// 没有给出的字段为 nil，表示和之前一样。
nonisolated struct AgentToolStep: Codable, Sendable, Equatable {
    enum Status: String, Codable, Sendable {
        case pending
        case inProgress = "in_progress"
        case completed
        case failed

        var isFinal: Bool { self == .completed || self == .failed }
    }

    let id: String
    /// 工具名，例如 `Bash`；代理没有给出时是类别，例如 `execute`。
    var name: String? = nil
    var title: String? = nil
    var status: Status? = nil
    /// 参数，JSON 对象。
    var input: Data? = nil
    var output: String? = nil
    var exitCode: Int? = nil
    /// 秒。代理没有给出时按收到更新的时间计算。
    var duration: TimeInterval? = nil
    /// 第一次收到的时间。
    var startedAt: Date? = nil

    mutating func merge(_ update: AgentToolStep, now: Date) {
        name = update.name ?? name
        title = update.title ?? title
        status = update.status ?? status
        input = Self.merging(input, update.input)
        output = update.output ?? output
        exitCode = update.exitCode ?? exitCode
        duration = update.duration ?? duration
        measureDuration(until: now)
    }

    mutating func measureDuration(until now: Date) {
        guard status?.isFinal == true, duration == nil, let startedAt else { return }
        duration = now.timeIntervalSince(startedAt)
    }

    private static func merging(_ old: Data?, _ new: Data?) -> Data? {
        guard let old, let new,
              let before = try? JSONSerialization.jsonObject(with: old) as? [String: Any],
              let after = try? JSONSerialization.jsonObject(with: new) as? [String: Any] else { return new ?? old }
        return try? JSONSerialization.data(withJSONObject: before.merging(after) { $1 }, options: .sortedKeys)
    }
}

// MARK: - 转换成聊天里的步骤

nonisolated extension AgentToolStep {
    /// 保存到聊天记录的参数和输出最多这么长，写入整个文件时参数可能很大。
    private static let maxSavedCharacters = 16_000

    /// 用和 ConchTalk 自己的工具相同的结构表示，聊天里才能用同一种样式显示。
    func toolCall(outcome: ToolOutcome? = nil) -> ToolCall {
        let name = name ?? "tool"
        var call = ToolCall(id: id, toolName: name, argumentsJSON: savedInput, explanation: title ?? name)
        call.outcome = outcome
        return call
    }

    var savedOutput: String {
        ToolResultContextPolicy.headTail(output ?? "", limit: Self.maxSavedCharacters)
    }

    /// 已经结束的调用的结果；还没有结束时返回 nil。
    var outcome: ToolOutcome? {
        guard let status, status.isFinal else { return nil }
        return ToolOutcome(status: status == .completed ? .succeeded : .failed, exitCode: exitCode, duration: duration)
    }

    private var savedInput: Data {
        guard let input, let value = try? JSONSerialization.jsonObject(with: input) else { return Data("{}".utf8) }
        guard input.count > Self.maxSavedCharacters else { return input }
        return (try? JSONSerialization.data(withJSONObject: Self.shortened(value))) ?? Data("{}".utf8)
    }

    private static func shortened(_ value: Any) -> Any {
        switch value {
        case let text as String: ToolResultContextPolicy.headTail(text, limit: maxSavedCharacters)
        case let list as [Any]: list.map(shortened)
        case let object as [String: Any]: object.mapValues(shortened)
        default: value
        }
    }
}

// MARK: - 一轮回复

nonisolated extension [AgentStreamEvent] {
    /// 加入新收到的事件。连续的文字合成一段；同一个调用的更新、新的计划替换原来的那一条。
    mutating func merge(_ event: AgentStreamEvent, now: Date = .now) {
        switch event {
        case .text(let text):
            if case .text(let previous)? = last { self[count - 1] = .text(previous + text) } else { append(event) }
        case .thinking(let text):
            if case .thinking(let previous)? = last { self[count - 1] = .thinking(previous + text) } else { append(event) }
        case .tool(let update):
            for index in indices.reversed() {
                guard case .tool(var step) = self[index], step.id == update.id else { continue }
                step.merge(update, now: now)
                self[index] = .tool(step)
                return
            }
            // 没见过的调用，又没说是什么，没有可以显示的内容
            guard update.title != nil || update.name != nil else { return }
            var step = update
            step.startedAt = now
            append(.tool(step))
        case .plan:
            if let index = lastIndex(where: { if case .plan = $0 { true } else { false } }) {
                self[index] = event
            } else {
                append(event)
            }
        case .agentConnected, .completed:
            append(event)
        }
    }

    /// 一轮结束后留在聊天里的消息，按发生的顺序。思考跟着它后面的那条消息。
    /// - Parameters:
    ///   - fallback: 代理一句话都没说时显示的文字。
    ///   - unfinished: 中途停下时，还没有结果的调用算作什么结果。
    func messages(
        source: MessageSource, fallback: String? = nil, unfinished: ToolOutcome.Status? = nil, now: Date = .now
    ) -> [Message] {
        var messages: [Message] = []
        var reasoning: String?
        func add(_ role: Message.MessageRole, _ content: String, call: ToolCall? = nil, output: String? = nil) {
            messages.append(Message(
                role: role,
                content: content,
                timestamp: now,
                toolCall: call,
                toolOutput: output,
                reasoningContent: reasoning,
                source: source
            ))
            reasoning = nil
        }
        for event in self {
            switch event {
            case .thinking(let text):
                reasoning = [reasoning, text].compactMap { $0 }.joined(separator: "\n\n")
            case .text(let text):
                let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { add(.assistant, text) }
            case .tool(let step):
                let call = step.toolCall(outcome: step.outcome ?? unfinished.map { ToolOutcome(status: $0) })
                add(.command, call.explanation, call: call, output: step.savedOutput)
            case .plan(let entries):
                guard let call = AgentPlanUpdate.toolCall(showing: entries) else { continue }
                add(.command, call.explanation, call: call)
            case .agentConnected, .completed:
                continue
            }
        }
        let spoke = messages.contains { $0.role == .assistant }
        if let fallback, !spoke {
            add(.assistant, fallback)
        } else if reasoning != nil {
            add(.assistant, "")
        }
        // 聊天记录按时间排序，同一时刻的几条消息要错开一点（10 微秒）。
        // 只能往前错：紧接着可能还有断线提示，它要排在最后；也不能错太多，否则会排到用户的问题前面
        for index in messages.indices {
            messages[index].timestamp = now.addingTimeInterval(Double(index + 1 - messages.count) / 100_000)
        }
        return messages
    }
}
