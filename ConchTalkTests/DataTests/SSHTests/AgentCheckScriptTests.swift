/// 文件说明：AgentCheckScriptTests，用本机 shell 真正执行查找代理的脚本。
import Foundation
import Testing
@testable import ConchTalk

@Suite("在服务器上查找代理", .timeLimit(.minutes(1)))
struct AgentCheckScriptTests {
    @Test("不认 --version 的程序不会卡住查找，报错也不当成版本")
    func findsAgentsThatDoNotKnowVersion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (name, body) in [
            // 只说 ACP 的程序：不看参数，一直读到输入结束
            ("amp-acp", "while read -r line; do echo \"$line\"; done"),
            ("vibe-acp", "echo \"error: unknown option '--version'\" >&2; exit 2"),
            ("grok", "echo 'grok 0.1.210 (abc: def)'; echo 'more'"),
        ] {
            let file = directory.appendingPathComponent(name)
            try "#!/bin/sh\n\(body)\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }

        // 标准输入接一个永远没有内容、也不结束的管道，和真实的 SSH 通道一样
        let script = SSHSessionManager.agentCheckScript(for: ["amp-acp", "vibe-acp", "grok", "kilo"])
        let result = try await runShell("""
            cd '\(directory.path)' && mkfifo input && exec <>input && PATH="$PWD:$PATH"; \(script)
            """)

        let tools = SSHSessionManager.parseAgentCheck(result.output)
        #expect(tools.map(\.name) == ["amp-acp", "vibe-acp", "grok", "kilo"])
        #expect(tools.map(\.available) == [true, true, true, false])
        #expect(tools.map(\.version) == [nil, nil, "grok 0.1.210 (abc: def)", nil])
        #expect(tools[0].path?.hasSuffix("/amp-acp") == true)
        #expect(tools[3].path == nil)
    }
}
