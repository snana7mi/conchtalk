/// 文件说明：ToolCallSummary，把一次工具调用整理成聊天里显示的内容。
import Foundation

/// ToolCallSummary：
/// 回答三个问题：在做什么、对什么做、改了哪些内容。
/// 参数来自模型，缺字段或类型不对时退回工具名和原始参数，不会显示空行。
struct ToolCallSummary {
    /// 一句话说明，优先用模型给出的说明。
    let title: String
    /// 实际执行的命令、路径、网址或关键词。
    let target: String
    /// 是不是一条 shell 命令，前面要显示 `$`。
    let isCommand: Bool
    /// 对文件内容的改动。
    let changes: [DiffLine]

    init(_ call: ToolCall) {
        let arguments = (try? call.decodedArguments()) ?? [:]
        let command = Self.command(in: arguments)
        isCommand = command != nil
        target = command ?? Self.target(for: call.toolName, arguments)
        changes = Self.changes(in: arguments)
        // Codex 等代理把命令或关键词本身当作说明，和下面一行重复
        let explanation = call.explanation.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRedundant = ["", call.toolName, target].contains(explanation.trimmingCharacters(in: CharacterSet(charactersIn: "`")))
        title = isRedundant ? Self.defaultTitle(for: call.toolName, arguments) : explanation
    }

    // MARK: - 说明

    private static func defaultTitle(for toolName: String, _ arguments: [String: Any]) -> String {
        let bundle = LanguageSettings.currentBundle
        return switch ToolDisplayInfo.canonicalName(for: toolName) {
        case "execute_ssh_command": String(localized: "Run command", bundle: bundle)
        case PollBackgroundCommandTool.toolName: String(localized: "Check background command", bundle: bundle)
        case "read_file": String(localized: "Read file", bundle: bundle)
        case "write_file": String(localized: "Write file", bundle: bundle)
        case "edit_file": String(localized: "Edit file", bundle: bundle)
        case "rollback_file": String(localized: "Restore file", bundle: bundle)
        case "upload_file": String(localized: "Upload file", bundle: bundle)
        case "find_files": String(localized: "Find files", bundle: bundle)
        case "grep_files": String(localized: "Search in files", bundle: bundle)
        case "web_search": String(localized: "Search the web", bundle: bundle)
        case "web_fetch": String(localized: "Open web page", bundle: bundle)
        case MemoryWriteTool.toolName:
            arguments["content"] is String
                ? String(localized: "Save to memory", bundle: bundle)
                : String(localized: "Remove from memory", bundle: bundle)
        case "activate_skill": String(localized: "Load skill", bundle: bundle)
        case "suggest_agent_connection": String(localized: "Connect a coding agent", bundle: bundle)
        case DispatchSubagentTool.toolName:
            String(localized: "Delegate to subagents: \((arguments["tasks"] as? [Any])?.count ?? 0)", bundle: bundle)
        default: toolName
        }
    }

    // MARK: - 对象

    /// Codex 等代理会把命令拆成数组。
    private static func command(in arguments: [String: Any]) -> String? {
        let value = arguments["command"] ?? arguments["cmd"]
        let text = (value as? String) ?? (value as? [String])?.joined(separator: " ")
        return text.flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func target(for toolName: String, _ arguments: [String: Any]) -> String {
        func text(_ keys: String...) -> String? {
            keys.lazy.compactMap { arguments[$0] as? String }.first { !$0.isEmpty }
        }
        switch toolName {
        case "upload_file":
            return [text("filename"), text("remote_path")].compactMap { $0 }.joined(separator: " → ")
        case "activate_skill":
            return [text("skill_name"), text("reference_path")].compactMap { $0 }.joined(separator: " / ")
        case MemoryWriteTool.toolName:
            return text("content") ?? ""
        case DispatchSubagentTool.toolName:
            let tasks = arguments["tasks"] as? [[String: Any]] ?? []
            return tasks.map { "\($0["subagent_type"] as? String ?? "?"): \($0["prompt"] as? String ?? "")" }.joined(separator: "\n")
        default:
            break
        }
        if let files = fileChanges(in: arguments) {
            return files.compactMap { $0["path"] as? String }.joined(separator: "\n")
        }
        let path = text("path", "file_path", "filePath", "abs_path", "notebook_path", "log_path")
        if let pattern = text("pattern") {
            return [pattern, path, text("include")].compactMap { $0 }.joined(separator: " · ")
        }
        if let path { return path + lineRange(arguments) }
        if let other = text("query", "url", "agent", "description", "prompt") { return other }

        let rest = arguments.filter { $0.key != "explanation" && !$0.key.hasPrefix("_") }
        guard !rest.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: rest, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func lineRange(_ arguments: [String: Any]) -> String {
        switch (arguments["start_line"] as? Int, arguments["end_line"] as? Int) {
        case (let start?, let end?): ":\(start)-\(end)"
        case (let start?, nil): ":\(start)-"
        case (nil, let end?): ":1-\(end)"
        case (nil, nil): ""
        }
    }

    // MARK: - 改动

    /// 逐行比较的行数上限。比较的开销随两边行数的乘积增长，更长的改动直接列出删除和新增的部分。
    private static let maxComparedLines = 200

    private static func changes(in arguments: [String: Any]) -> [DiffLine] {
        func lines(_ keys: String...) -> [String]? {
            guard let text = keys.lazy.compactMap({ arguments[$0] as? String }).first else { return nil }
            return text.isEmpty ? [] : text.trimmingSuffix("\n").components(separatedBy: "\n")
        }
        if let old = lines("old_text", "old_string", "oldText"), let new = lines("new_text", "new_string", "newText") {
            guard old.count <= maxComparedLines, new.count <= maxComparedLines else {
                return old.map(DiffLine.removed) + new.map(DiffLine.added)
            }
            return LineDiff.diff(old: old, new: new)
        }
        if let files = fileChanges(in: arguments) { return files.flatMap { changes(inFile: $0) } }
        // base64 内容没法读，不显示
        guard arguments["path"] != nil || arguments["file_path"] != nil,
              arguments["encoding"] as? String != "base64",
              let content = lines("content") else { return [] }
        return content.map(DiffLine.added)
    }

    /// Codex 一次可以改多个文件：`changes: [{path, kind, diff}]`。
    private static func fileChanges(in arguments: [String: Any]) -> [[String: Any]]? {
        guard let files = arguments["changes"] as? [[String: Any]], !files.isEmpty else { return nil }
        return files
    }

    /// 新建和删除时 `diff` 是文件内容，修改时是 unified diff。
    private static func changes(inFile file: [String: Any]) -> [DiffLine] {
        guard let diff = file["diff"] as? String, !diff.isEmpty else { return [] }
        let lines = diff.trimmingSuffix("\n").components(separatedBy: "\n")
        switch file["kind"] as? String {
        case "add": return lines.map(DiffLine.added)
        case "delete": return lines.map(DiffLine.removed)
        default:
            return lines.compactMap { line in
                if ["@@", "+++", "---", "\\"].contains(where: line.hasPrefix) { return nil }
                switch line.first {
                case "+": return .added(String(line.dropFirst()))
                case "-": return .removed(String(line.dropFirst()))
                default: return .context(String(line.dropFirst()))
                }
            }
        }
    }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
