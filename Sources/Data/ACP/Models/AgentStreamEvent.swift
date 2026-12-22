/// 文件说明：AgentStreamEvent，编码代理流式输出的事件类型。

import Foundation
@preconcurrency import ACPModel

/// AgentStreamEvent：ACP 直连模式流式输出的结构化事件。
/// 通过 `[ACP]` 前缀 + JSON 编码传输，ChatViewModel 解码后渲染结构化卡片。
nonisolated enum AgentStreamEvent: Codable, Sendable, Equatable {
    case agentConnected(name: String)
    case thinking(String)
    case text(String)
    case tool(AgentToolStep)
    case plan([AgentPlanEntry])
    case completed

    /// 编码为带 [ACP] 前缀的字符串，用于通过 ToolProtocol 的 String 流传输。
    /// 末尾追加换行符，确保 TaskExecutionCoordinator 中按行分割时能正确解析。
    func encodeToStreamLine() throws -> String {
        let data = try JSONEncoder().encode(self)
        guard let json = String(data: data, encoding: .utf8) else {
            throw ACPConnectionError.protocolError("Failed to encode AgentStreamEvent")
        }
        return "[ACP]" + json + "\n"
    }

    /// 从带 [ACP] 前缀的字符串解码。
    static func decodeFromStreamLine(_ line: String) -> AgentStreamEvent? {
        guard line.hasPrefix("[ACP]") else { return nil }
        let json = String(line.dropFirst(5))
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(AgentStreamEvent.self, from: data)
    }

    /// 从 ACPModel SessionUpdate 转换为内部 AgentStreamEvent。
    /// 返回 nil 表示忽略该更新（如 usage_update）。
    static func from(_ update: SessionUpdate) -> AgentStreamEvent? {
        switch update {
        case .agentMessageChunk(let content):
            if case .text(let textContent) = content {
                return textContent.text.isEmpty ? nil : .text(textContent.text)
            }
            return nil

        case .agentThoughtChunk(let content):
            if case .text(let textContent) = content {
                return textContent.text.isEmpty ? nil : .thinking(textContent.text)
            }
            return nil

        case .userMessageChunk:
            return nil

        case .toolCall(let call):
            return .tool(AgentToolStep(
                id: call.toolCallId, title: call.title, kind: call.kind, status: call.status ?? .pending, content: call.content,
                locations: call.locations, rawInput: call.rawInput, rawOutput: call.rawOutput, meta: call._meta
            ))

        case .toolCallUpdate(let update):
            return .tool(AgentToolStep(
                id: update.toolCallId, title: update.title, kind: update.kind, status: update.status, content: update.content ?? [],
                locations: update.locations, rawInput: update.rawInput, rawOutput: update.rawOutput, meta: update._meta
            ))

        case .plan(let plan):
            let entries = plan.entries.map {
                AgentPlanEntry(title: $0.content, status: $0.status.rawValue)
            }
            return .plan(entries)

        case .planUpdate(let update):
            // 当前 UI 以条目列表展示计划；文件和 Markdown 计划待对应视图支持后再呈现。
            guard case .items(let items) = update.plan else { return nil }
            let entries = items.entries.map {
                AgentPlanEntry(title: $0.content, status: $0.status.rawValue)
            }
            return .plan(entries)

        case .planRemoved:
            return nil

        case .availableCommandsUpdate, .currentModeUpdate, .configOptionUpdate,
             .sessionInfoUpdate, .usageUpdate:
            return nil
        }
    }
}

/// AgentPlanEntry：代理执行计划中的步骤（UI 展示用）。
nonisolated struct AgentPlanEntry: Codable, Sendable, Equatable {
    let title: String
    let status: String?
}

// MARK: - ACP 工具调用

nonisolated extension AgentToolStep {
    /// `_meta` 里的工具名。ACP 只规定了类别，Claude Code 的工具名由 `ClaudeCodeMessageTranslator` 放在这里。
    static let toolNameKey = "toolName"

    fileprivate init(
        id: String, title: String?, kind: ToolKind?, status: ToolStatus?, content: [ToolCallContent],
        locations: [ToolLocation]?, rawInput: AnyCodable?, rawOutput: AnyCodable?, meta: [String: AnyCodable]?
    ) {
        let result = rawOutput.map { Self.fields(of: $0) } ?? [:]
        self.init(
            id: id,
            name: meta?[Self.toolNameKey]?.value as? String ?? kind?.rawValue,
            title: title.flatMap { $0.isEmpty ? nil : $0 },
            status: status.flatMap { Status(rawValue: $0.rawValue) },
            input: Self.input(rawInput, content: content, locations: locations),
            output: Self.output(content, rawOutput: rawOutput, fields: result),
            exitCode: (result["exit_code"] ?? result["exitCode"]) as? Int,
            duration: (result["duration_ms"] as? Double).map { $0 / 1000 }
        )
    }

    private static func fields(of value: AnyCodable) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(value) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    /// 有的代理不给参数，只在 `locations` 和 `diff` 里说明是哪个文件、改了什么。
    private static func input(_ rawInput: AnyCodable?, content: [ToolCallContent], locations: [ToolLocation]?) -> Data? {
        var input = rawInput.map { fields(of: $0) } ?? [:]
        for case .diff(let diff) in content where input["new_string"] == nil && input["newText"] == nil {
            input["path"] = diff.path
            input["oldText"] = diff.oldText ?? ""
            input["newText"] = diff.newText
        }
        let hasTarget = ["path", "file_path", "filePath", "abs_path", "command", "pattern"].contains { input[$0] != nil }
        if !hasTarget, let path = locations?.lazy.compactMap(\.path).first { input["path"] = path }
        guard !input.isEmpty else { return nil }
        return try? JSONSerialization.data(withJSONObject: input, options: .sortedKeys)
    }

    private static func output(_ content: [ToolCallContent], rawOutput: AnyCodable?, fields: [String: Any]) -> String? {
        let texts = content.compactMap { item in
            if case .content(.text(let text)) = item { text.text } else { nil }
        }
        if !texts.isEmpty { return texts.joined(separator: "\n") }
        if let text = rawOutput?.value as? String { return text }
        return ["output", "aggregated_output", "stdout", "content", "text"].lazy.compactMap { fields[$0] as? String }.first
    }
}
