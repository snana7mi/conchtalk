/// 文件说明：RemoteAgentProcessTests，验证代理启动时报告的进程号，以及断开时只结束这一个代理。
import Foundation
import Testing
@testable import ConchTalk

@Suite("只结束自己启动的代理", .timeLimit(.minutes(1)))
struct RemoteAgentProcessTests {
    // MARK: - 结束

    /// 执行结束脚本，但 `kill` 只打印参数，不发信号；`sleep` 不等待。
    private func signals(pid: String, startTime: String) async throws -> [String] {
        // 描述符 3 让后台部分也占着输出通道，这样能等到它做完
        let standIn = "exec 3>&1; kill() { echo \"kill $*\" >&3; }; sleep() { :; }\n"
        let script = shellEscape(standIn + RemoteAgentProcess.endScript)
        let result = try await runShell("sh -c \(script) conchtalk \(shellEscape(pid)) \(shellEscape(startTime))")
        #expect(result.exitCode == 0)
        return result.output.split(separator: "\n").map(String.init).sorted()
    }

    @Test("不是正常进程号就不发任何信号", arguments: [
        "", " ", "0", "1", "-1", "01", "+1", "0x1", "1 2", "1:1", "*", "abc", "12x", "4294967295", "4294967297", "99999999999999999999",
    ])
    func refusesUnsafeIDs(pid: String) async throws {
        // 启动时间用 1 号进程真正的启动时间，这样只有对进程号的检查在起作用
        let started = try await runShell("LC_ALL=C TZ=UTC0 ps -o lstart= -p 1").output
        let startTime = started.split(whereSeparator: \.isWhitespace).joined(separator: "_")
        #expect(try await signals(pid: pid, startTime: startTime) == [])
    }

    @Test("只给这个代理和它启动的进程发信号，命令行相同的另一个不受影响")
    func signalsOnlyThisAgent() async throws {
        let script = try StandInProcess.makeScript()
        let mine = try await StandInProcess(script: script)
        let other = try await StandInProcess(script: script)
        defer {
            mine.stop()
            other.stop()
            StandInProcess.removeScript(script)
        }

        let ids = [mine.identity.pid, mine.child]
        let expected = ["TERM", "KILL"].flatMap { signal in ids.map { "kill -\(signal) \($0)" } }.sorted()
        #expect(try await signals(pid: "\(mine.identity.pid)", startTime: mine.identity.startTime) == expected)
        #expect(mine.isRunning && other.isRunning, "这里的 kill 是替身，两个都应该还在")
    }

    @Test("启动时间对不上，说明进程号已经属于别的进程，不发信号", arguments: ["", "Thu_Jan_1_00:00:00_1970", "*"])
    func refusesReusedID(startTime: String) async throws {
        let script = try StandInProcess.makeScript()
        let process = try await StandInProcess(script: script)
        defer {
            process.stop()
            StandInProcess.removeScript(script)
        }
        #expect(try await signals(pid: "\(process.identity.pid)", startTime: startTime) == [])
    }

    // MARK: - 启动

    /// 与服务器上一样：登录 shell 从标准输入读到启动命令，先加载用户配置，再启动代理。
    private func startLine(_ agent: RemoteAgentProcess, _ command: String) -> String {
        SSHSessionManager.shellInitPrefix + agent.startCommand(for: command)
    }

    @Test("报告的就是代理自己，`.profile` 放到后台的程序不算代理启动的", arguments: ["sh", "bash", "zsh", "dash", "ksh"])
    func reportsTheAgentItself(shell: String) async throws {
        let script = try StandInProcess.makeScript()
        let home = URL(fileURLWithPath: script).deletingLastPathComponent().path
        try Data("sleep 60 &\necho \"background $!\"\n".utf8).write(to: URL(fileURLWithPath: home + "/.profile"))
        let agent = RemoteAgentProcess()
        let line = shellEscape(startLine(agent, "exec \(shellEscape(script)) acp"))
        let output = try makePipe()
        let pipeline = try spawnShell("printf '%s\\n' \(line) | /bin/\(shell)", stdout: output.write, stderr: output.write, home: home)
        close(output.write)

        var background: pid_t?
        for try await line in FileHandle(fileDescriptor: output.read, closeOnDealloc: true).bytes.lines {
            if line.hasPrefix("background ") { background = pid_t(line.dropFirst(11)) }
            if agent.takeReport(line) { break }
        }
        let identity = try #require(await agent.reportedIdentity())
        let child = try await StandInProcess.child(of: identity.pid, script: script)
        let ids = [identity.pid, child]
        let expected = ["TERM", "KILL"].flatMap { signal in ids.map { "kill -\(signal) \($0)" } }.sorted()
        #expect(try await signals(pid: "\(identity.pid)", startTime: identity.startTime) == expected)

        // 两个 `sleep` 都是上面刚启动的，结束后代理和外层 shell 依次退出
        if let background { kill(background, SIGTERM) }
        kill(child, SIGTERM)
        #expect(background != nil)
        #expect(waitForExit(of: pipeline) == 0)
        StandInProcess.removeScript(script)
    }

    @Test("代理原样收到后面的输入，退出后没有 shell 把输入当命令执行", arguments: ["sh", "bash", "zsh", "dash", "ksh"])
    func inputReachesTheAgent(shell: String) async throws {
        let agent = RemoteAgentProcess()
        let command = "exec sh -c 'read -r a; read -r b; printf \"%s\\n\" \"$a\" \"$b\"'"
        let start = shellEscape(startLine(agent, command))
        let messages = [#"{"id":1,"text":"$HOME 'a' `id` \\n 检查"}"#, "{}"]
        let input = (messages + ["echo executed"]).map(shellEscape).joined(separator: " ")
        // App 也是先发启动命令，再发消息。dash 会提前读走已经到达的输入，两样一起到就丢了
        let result = try await runShell("""
            { printf '%s\\n' \(start); sleep 0.5; printf '%s\\n' \(input); } | HOME=/nonexistent /bin/\(shell)
            """)
        let lines = result.output.split(separator: "\n").map(String.init)
        #expect(lines.filter { !agent.takeReport($0) } == messages)
    }

    /// 关闭通道时 shell 可能还在加载用户配置。这时 App 已经收不到进程号，代理就不该再启动。
    @Test("通道已经关闭时不启动代理", arguments: ["%@ >&-", "{ sleep 0.3; %@; } | true; sleep 0.6"])
    func doesNotStartAfterClosing(channel: String) async throws {
        let started = FileManager.default.temporaryDirectory.appendingPathComponent("started-\(UUID().uuidString)").path
        let start = RemoteAgentProcess().startCommand(for: "echo started > \(shellEscape(started))")
        _ = try await runShell("(" + channel.replacingOccurrences(of: "%@", with: "(\(start))") + ") 2>/dev/null")
        #expect(!FileManager.default.fileExists(atPath: started))

        _ = try await runShell(start)
        #expect(FileManager.default.fileExists(atPath: started), "通道正常时同一条命令会启动代理")
        try? FileManager.default.removeItem(atPath: started)
    }

    /// 退出码不为零时 SSH 库会报错；被信号结束时通道照常关闭，App 才会当成断开处理。
    @Test("代理的退出码原样传回，被信号结束时算正常关闭", arguments: [("exit 3", 3), ("exec sh -c 'kill -KILL $$'", 0), ("true", 0)])
    func keepsExitCode(command: String, expected: Int32) async throws {
        let result = try await runShell("(\(RemoteAgentProcess().startCommand(for: command))) 2>/dev/null")
        #expect(result.exitCode == expected)
    }

    @Test("终端回显、伪造的行和第二份报告都不算数")
    func recognizesOnlyTheReport() async throws {
        let agent = RemoteAgentProcess()
        let startLine = startLine(agent, "exec agent acp")
        let marker = try #require(startLine.firstMatch(of: /conchtalk-agent-[0-9A-F-]+/)).output
        let echoed = startLine[marker.startIndex...]
        for line in [startLine, String(echoed), "\(marker)", "\(marker) $$ x", "conchtalk-agent-0 5 x", #"{"text":"\#(marker) 5 x"}"#, ""] {
            #expect(!agent.takeReport(line), "\(line)")
        }
        #expect(agent.takeReport("\(marker) 4711 Wed Dec 23 11:25:42 2026   "))
        #expect(agent.takeReport("\(marker) 4712 8"))
        #expect(await agent.reportedIdentity() == .init(pid: 4711, startTime: "Wed_Dec_23_11:25:42_2026"))
    }

    @Test("报告里缺启动时间或进程号不正常，就当作不知道", arguments: ["4711", "1 5", "0 5", "-1 5"])
    func incompleteReportIsUnknown(report: String) async throws {
        let agent = RemoteAgentProcess()
        let marker = try #require(agent.startCommand(for: "agent").firstMatch(of: /conchtalk-agent-[0-9A-F-]+/)).output
        #expect(agent.takeReport("\(marker) \(report)"))
        let start = ContinuousClock.now
        #expect(await agent.reportedIdentity() == nil)
        #expect(ContinuousClock.now - start < .seconds(5), "不会再有别的报告，不用等满时限")
    }
}
