/// 文件说明：ToolCallSummaryTests，验证工具调用整理成聊天里显示的内容。
import Testing
import Foundation
@testable import ConchTalk

@Suite("ToolCallSummary")
@MainActor
struct ToolCallSummaryTests {
    private func summary(_ tool: String, _ arguments: [String: Any], _ explanation: String = "") -> ToolCallSummary {
        ToolCallSummary(TestFixtures.makeToolCall(toolName: tool, arguments: arguments, explanation: explanation))
    }

    private func localized(_ key: String.LocalizationValue) -> String {
        String(localized: key, bundle: LanguageSettings.currentBundle)
    }

    @Test("命令显示完整内容，标题用模型的说明")
    func commandShowsItsText() {
        let step = summary("execute_ssh_command", ["command": "df -h /", "explanation": "看磁盘"], "看磁盘")
        #expect(step.title == "看磁盘")
        #expect(step.target == "df -h /")
        #expect(step.isCommand)
        #expect(step.changes.isEmpty)
    }

    @Test("没有说明或说明只是工具名时，标题用工具的名称")
    func fallsBackToTheToolTitle() {
        #expect(summary("read_file", ["path": "/a"]).title == localized("Read file"))
        #expect(summary("read_file", ["path": "/a"], "read_file").title == localized("Read file"))
        #expect(summary("my_custom_tool", ["x": 1]).title == "my_custom_tool")
    }

    @Test("代理把命令或关键词当作说明时不重复显示")
    func replacesRedundantExplanations() {
        #expect(summary("execute", ["command": "npm test"], "npm test").title == localized("Run command"))
        #expect(summary("execute", ["command": "npm test"], "`npm test`").title == localized("Run command"))
        #expect(summary("web_search", ["query": "swift"], "swift").title == localized("Search the web"))
        #expect(summary("execute", ["command": "npm test"], "Run the tests").title == "Run the tests")
    }

    @Test("其他编码代理的工具名显示成同样的标题", arguments: [
        ("Bash", "Run command"), ("Read", "Read file"), ("Edit", "Edit file"), ("Write", "Write file"),
        ("Glob", "Find files"), ("Grep", "Search in files"), ("WebFetch", "Open web page"), ("execute", "Run command"),
    ])
    func translatesOtherAgentsTools(name: String, title: String) {
        #expect(summary(name, ["command": "x"], name).title == String(localized: .init(title), bundle: LanguageSettings.currentBundle))
    }

    @Test("按工具显示操作的对象")
    func showsTheTarget() {
        #expect(summary("read_file", ["path": "/etc/hosts", "start_line": 3, "end_line": 9]).target == "/etc/hosts:3-9")
        #expect(summary("read_file", ["path": "/etc/hosts", "start_line": 3]).target == "/etc/hosts:3-")
        #expect(summary("read_file", ["path": "/etc/hosts", "end_line": 9]).target == "/etc/hosts:1-9")
        #expect(summary("grep_files", ["pattern": "error", "path": "/var/log", "include": "*.log"]).target == "error · /var/log · *.log")
        #expect(summary("upload_file", ["filename": "a.png", "remote_path": "/srv/a.png"]).target == "a.png → /srv/a.png")
        #expect(summary("web_search", ["query": "nginx"]).target == "nginx")
        #expect(summary("dispatch_subagent", ["tasks": [["subagent_type": "explorer", "prompt": "look"]]]).target.contains("explorer"))
        #expect(summary("Bash", ["cmd": ["ls", "-la"]]).target == "ls -la")
    }

    @Test("不认识的参数原样显示，不会空着")
    func unknownArgumentsAreShownAsJSON() {
        let step = summary("mcp_tool", ["repo": "a/b", "explanation": "x"])
        #expect(step.target == #"{"repo":"a/b"}"#)
        #expect(!step.isCommand)
    }

    @Test("编辑显示逐行改动，写入显示新增的行，二进制内容不显示")
    func showsChanges() {
        let edit = summary("edit_file", ["path": "/a", "old_text": "x\ny", "new_text": "x\nz\n"])
        #expect(edit.changes == [.context("x"), .removed("y"), .added("z")])
        #expect(summary("write_file", ["path": "/a", "content": "one\ntwo\n"]).changes == [.added("one"), .added("two")])
        #expect(summary("write_file", ["path": "/a", "content": "AAAA", "encoding": "base64"]).changes.isEmpty)
        #expect(summary("Edit", ["file_path": "/a", "old_string": "x", "new_string": ""]).changes == [.removed("x")])
        #expect(summary("memory_write", ["content": "note"]).changes.isEmpty)
    }

    @Test("记忆：保存时显示内容，只删除时说明是删除")
    func memoryTitles() {
        let saved = summary("memory_write", ["content": "应用在 3020 端口", "forget": ["ab12cd"]])
        #expect(saved.target == "应用在 3020 端口")
        #expect(saved.title != summary("memory_write", ["forget": ["ab12cd"]]).title)
    }

    @Test("很长的改动不逐行比较，直接列出删除和新增")
    func longEditsAreListedWithoutComparing() {
        let old = (1...300).map { "old \($0)" }.joined(separator: "\n")
        let changes = summary("edit_file", ["path": "/a", "old_text": old, "new_text": "new"]).changes
        #expect(changes.count == 301)
        #expect(changes.last == .added("new"))
    }

    @Test("Codex 一次改多个文件时列出全部路径和改动")
    func showsSeveralFiles() {
        let step = summary("edit", ["changes": [
            ["path": "a.txt", "kind": "update", "diff": "--- a\n+++ b\n@@ -1,2 +1,2 @@\n keep\n-old\n+new\n"],
            ["path": "b.txt", "kind": "add", "diff": "hello\n"],
            ["path": "c.txt", "kind": "delete", "diff": "bye"],
        ]])
        #expect(step.target == "a.txt\nb.txt\nc.txt")
        #expect(step.changes == [.context("keep"), .removed("old"), .added("new"), .added("hello"), .removed("bye")])
    }

    @Test("去掉共同的缩进，保留行与行之间的缩进差别")
    func outdentsTogether() {
        #expect(LineDiff.outdented([.removed("    a"), .added("      b"), .added("")]) == [.removed("a"), .added("  b"), .added("")])
        #expect(LineDiff.outdented([.added("a"), .added("  b")]) == [.added("a"), .added("  b")])
    }

    @Test("会改动服务器的工具有标记")
    func marksToolsThatChangeTheServer() {
        func changes(_ tool: String, _ arguments: [String: Any] = [:]) -> Bool {
            ToolDisplayInfo.changesServer(TestFixtures.makeToolCall(toolName: tool, arguments: arguments))
        }
        #expect(changes("edit_file") && changes("Write") && changes("upload_file"))
        #expect(changes("execute_ssh_command", ["command": "rm x", "is_destructive": true]))
        #expect(!changes("execute_ssh_command", ["command": "ls", "is_destructive": false]))
        #expect(!changes("read_file") && !changes("memory_write"))
    }
}
