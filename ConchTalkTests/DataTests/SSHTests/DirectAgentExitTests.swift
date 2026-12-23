/// 文件说明：DirectAgentExitTests，经本机 SSH 服务端验证离开直连模式、连接失败和取消时结束哪个代理进程。
import Foundation
import Testing
@testable import ConchTalk
@preconcurrency import ACPModel

/// 本机 SSH 服务端不启动代理，只报告测试自己启动的替身进程；App 发来的结束命令会在本机真的执行。
/// 所以代理路径总是用替身脚本的路径：它每次都不同，就算 App 又改回按路径查找，也只会碰到替身。
@Suite("离开直连模式时只结束自己启动的代理", .timeLimit(.minutes(1)))
@MainActor
struct DirectAgentExitTests {
    /// 两个替身运行同一个脚本，命令行完全相同：`mine` 由会话启动，`users` 像用户自己在终端里开的。
    private func withStandIns(
        _ body: (_ mine: StandInProcess, _ users: StandInProcess) async throws -> Void
    ) async throws {
        let script = try StandInProcess.makeScript()
        let mine = try await StandInProcess(script: script)
        let users = try await StandInProcess(script: script)
        defer {
            mine.stop()
            users.stop()
            StandInProcess.removeScript(script)
        }
        try await body(mine, users)
        #expect(users.isRunning, "用户自己开的代理必须还在")
    }

    private func session(_ type: AgentType, like process: StandInProcess, on fixture: LoopbackSSHFixture) async throws -> DirectAgentSession {
        try await fixture.connectAccepting()
        let client = try #require(await fixture.manager.getClient(for: fixture.server.id)?.citadelClient)
        return DirectAgentSession(agentInfo: AgentInfo(type: type, path: process.script, version: nil), sshClient: client)
    }

    @Test("离开后代理和它的子进程都结束，命令行相同的另一个继续运行", arguments: [AgentType.claude, .codex, .opencode])
    func leaving(type: AgentType) async throws {
        try await withStandIns { mine, users in
            let agent = StandInAgent(type: type, answer: [], process: mine.identity)
            let fixture = try await LoopbackSSHFixture(agent: agent.reply)
            let session = try await session(type, like: mine, on: fixture)
            try await session.connect(cwd: "/tmp")
            #expect(mine.isRunning)

            let start = ContinuousClock.now
            await session.disconnect()
            #expect(ContinuousClock.now - start < .seconds(2), "离开时不能让用户等")
            // App 离开后马上关闭整条连接，其余的事由服务器自己做完
            await fixture.tearDown()
            #expect(try await mine.hasEnded(within: .seconds(5)))
        }
    }

    @Test("连接失败时，已经启动的代理也要结束", arguments: [AgentType.claude, .codex, .opencode])
    func failedConnection(type: AgentType) async throws {
        try await withStandIns { mine, users in
            let identity = mine.identity
            let fixture = try await LoopbackSSHFixture { line in
                // 启动后报告进程号，收到第一条消息就关闭输出
                line.hasPrefix("{") ? .init(lines: [], exits: true) : .init(lines: [StandInAgent.report(identity, startLine: line)])
            }
            let session = try await session(type, like: mine, on: fixture)
            await #expect(throws: (any Error).self) { try await session.connect(cwd: "/tmp") }
            #expect(try await mine.hasEnded(within: .seconds(5)))
            await fixture.tearDown()
        }
    }

    /// 取消时代理可能刚要启动，进程号还在路上：取消立即返回，收到进程号以后再结束它。
    @Test("取消连接时不等待，代理报告进程号以后仍然会结束", arguments: [AgentType.claude, .codex])
    func cancelledConnection(type: AgentType) async throws {
        try await withStandIns { mine, users in
            let identity = mine.identity
            let fixture = try await LoopbackSSHFixture { line in
                line.hasPrefix("{") ? .init(lines: []) : .init(lines: [StandInAgent.report(identity, startLine: line)], delay: .seconds(1))
            }
            let session = try await session(type, like: mine, on: fixture)
            let attempt = Task { try await session.connect(cwd: "/tmp") }
            try await Task.sleep(for: .milliseconds(300))
            let start = ContinuousClock.now
            attempt.cancel()
            _ = await attempt.result
            #expect(ContinuousClock.now - start < .milliseconds(500))
            #expect(mine.isRunning)
            #expect(try await mine.hasEnded(within: .seconds(6)))
            await fixture.tearDown()
        }
    }

    @Test("代理没有报告进程号，就什么也不结束，离开也不会一直等")
    func unknownProcess() async throws {
        try await withStandIns { mine, users in
            let fixture = try await LoopbackSSHFixture(agent: StandInAgent(type: .opencode, answer: []).reply)
            let session = try await session(.opencode, like: mine, on: fixture)
            try await session.connect(cwd: "/tmp")
            let start = ContinuousClock.now
            await session.disconnect()
            #expect(ContinuousClock.now - start < .seconds(5))
            await fixture.tearDown()
            #expect(mine.isRunning)
        }
    }

    @Test("报告不会混进代理的输出，也不会出现在错误信息里")
    func reportStaysInternal() async throws {
        try await withStandIns { mine, users in
            let identity = mine.identity
            let fixture = try await LoopbackSSHFixture { line in
                line.hasPrefix("{") ? .init(lines: [line]) : .init(lines: ["欢迎", StandInAgent.report(identity, startLine: line), "{}"])
            }
            try await fixture.connectAccepting()
            let client = try #require(await fixture.manager.getClient(for: fixture.server.id)?.citadelClient)

            let process = SSHProcessTransport(sshClient: client, command: mine.script)
            try await process.start()
            try await process.writeLine(#"{"id":1}"#)
            var lines: [String] = []
            for try await line in process.lines {
                lines.append(line)
                if lines.count == 3 { break }
            }
            #expect(lines == ["欢迎", "{}", #"{"id":1}"#])

            let acp = SSHACPTransport(sshClient: client, agentCommand: mine.script)
            try await acp.start()
            try await acp.send(.notification(.init(method: "test", params: nil)))
            for try await _ in acp.messages { break }
            #expect(acp.diagnosticLog.lines == ["欢迎"])
            await fixture.tearDown()
        }
    }
}
