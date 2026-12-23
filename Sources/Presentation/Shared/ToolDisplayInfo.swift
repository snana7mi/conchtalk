/// 文件说明：ToolDisplayInfo，统一管理工具的图标，以及它是否会改动服务器。
import Foundation

/// ToolDisplayInfo：
/// 工具名来自 ConchTalk 自己的工具，也可能来自直连的编码代理（如 `Bash`、`Edit`、`execute`），
/// 后者按名称里的关键词归类。
enum ToolDisplayInfo {
    /// 含义相同的 ConchTalk 工具名，标题和图标只按这些名称区分。其余名称原样返回。
    static func canonicalName(for toolName: String) -> String {
        switch toolName.lowercased() {
        case "bash", "shell", "execute", "exec_command": "execute_ssh_command"
        case "read": "read_file"
        case "write": "write_file"
        case "edit", "multiedit", "apply_patch": "edit_file"
        case "glob": "find_files"
        case "grep", "search": "grep_files"
        case "websearch": "web_search"
        case "webfetch", "fetch": "web_fetch"
        default: toolName
        }
    }

    /// 工具的 SF Symbol 名称。
    static func icon(for toolName: String) -> String {
        let toolName = canonicalName(for: toolName)
        switch toolName {
        case "poll_background_command": return "text.alignleft"
        case "rollback_file": return "arrow.uturn.backward"
        case "upload_file": return "arrow.up.doc"
        case "find_files": return "doc.text.magnifyingglass"
        case "grep_files": return "text.magnifyingglass"
        case "web_search": return "magnifyingglass"
        case MemoryWriteTool.toolName: return "bookmark"
        case "activate_skill": return "wand.and.stars"
        case "dispatch_subagent": return "person.2"
        case "suggest_agent_connection": return "bolt"
        default: break
        }
        let name = toolName.lowercased()
        func matches(_ words: String...) -> Bool { words.contains { name.contains($0) } }
        if matches("write", "edit", "move", "patch", "file change") { return "square.and.pencil" }
        if matches("delete", "remove") { return "trash" }
        if matches("fetch", "web") { return "globe" }
        if matches("search", "grep", "glob", "find") { return "magnifyingglass" }
        if matches("read") { return "doc.text" }
        if matches("list", "directory") { return "folder" }
        if matches("ssh", "bash", "shell", "exec", "run", "command", "terminal") { return "terminal" }
        if matches("task", "agent") { return "person.2" }
        return "wrench"
    }

    /// 这次调用是否会改动服务器。命令以模型自报的 `is_destructive` 为准，只用于显示；是否放行由安全门判断。
    static func changesServer(_ call: ToolCall) -> Bool {
        if call.toolName == "execute_ssh_command" {
            return (try? call.decodedArguments())?["is_destructive"] as? Bool == true
        }
        if call.toolName == MemoryWriteTool.toolName { return false }
        let name = call.toolName.lowercased()
        return ["write", "edit", "rollback", "upload", "delete", "move", "patch", "file change"].contains { name.contains($0) }
    }
}
