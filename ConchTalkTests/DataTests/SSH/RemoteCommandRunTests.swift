/// 文件说明：RemoteCommandRunTests，用本机 SSH 服务端真正执行命令，验证退出码、部分输出、超时、断线与停止。
import Foundation
import Testing
@testable import ConchTalk

@Suite("远端命令的执行结果", .timeLimit(.minutes(1)))
struct RemoteCommandRunTests {
    @Test("退出码非 0 不算异常，输出和退出码都保留")
    func nonZeroExitKeepsOutput() async throws {
        try await withClient { client in
            let result = try await client.run(command: "echo out; echo err >&2; exit 3", timeout: 10) { _ in }
            #expect(result.ending == .exited(3))
            #expect(result.output.contains("out\n"))
            #expect(result.output.contains("err\n"))
            #expect(result.duration < 5)
        }
    }

    @Test("有几个字节不是完整的 UTF-8 时，其余输出照常返回")
    func undecodableBytesKeepTheRest() async throws {
        try await withClient { client in
            // 「你好」只收到前 4 个字节
            let cut = try await client.execute(command: #"printf '\344\275\240\345'"#)
            #expect(cut == "你")
            // 中间夹着一个不合法的字节
            let mixed = try await client.execute(command: #"printf 'a\377b'"#)
            #expect(mixed == "a\u{FFFD}b")
        }
    }

    @Test("超时后保留已经收到的输出，不带内部标记")
    func timeoutKeepsPartialOutput() async throws {
        try await withClient { client in
            let result = try await client.run(command: "echo started; sleep 30; echo finished", timeout: 1) { _ in }
            #expect(result.ending == .timedOut(stopped: true))
            #expect(result.output == "started\n")
        }
    }

    /// SSH 要等占着输出的进程全部结束才关闭通道，后台进程会让命令一直「执行」到超时。
    @Test("命令留下的后台进程不会拖住结果")
    func backgroundChildDoesNotBlockTheResult() async throws {
        try await withClient { client in
            let result = try await client.run(command: "sleep 17 & echo $!", timeout: 20) { _ in }
            #expect(result.ending == .exited(0))
            #expect(result.duration < 8)

            // 只断开输出，不替用户结束后台进程
            let pid = try #require(pid_t(result.output.trimmingCharacters(in: .newlines)))
            #expect(kill(pid, 0) == 0)
            kill(pid, SIGKILL)
        }
    }

    @Test("执行过程中回报已有的输出")
    func reportsOutputWhileRunning() async throws {
        try await withClient { client in
            let reports = LockedBox<[String]>([])
            _ = try await client.run(command: "echo one; sleep 1; echo two", timeout: 10) { text in
                reports.set(reports.value + [text])
            }
            #expect(reports.value.first == "one\n")
        }
    }

    @Test("执行途中断线，结果是未知而不是成功")
    func connectionLostWhileRunning() async throws {
        try await withFixture { fixture, client in
            let started = LockedBox(false)
            async let running = client.run(command: "echo started; sleep 3; echo finished", timeout: 20) { _ in
                started.set(true)
            }
            while !started.value { try await Task.sleep(for: .milliseconds(10)) }
            await fixture.ssh.dropConnections()

            let result = try await running
            #expect(result.ending == .connectionLost)
            #expect(result.output == "started\n")
        }
    }

    @Test("停止任务时一并结束服务器上的命令")
    func cancellationStopsTheRemoteCommand() async throws {
        try await withClient { client in
            let pid = LockedBox<pid_t>(0)
            let task = Task {
                try await client.run(command: "echo $$; exec sleep 19", timeout: 60) { text in
                    pid.set(pid_t(text.trimmingCharacters(in: .newlines)) ?? 0)
                }
            }
            while pid.value == 0 { try await Task.sleep(for: .milliseconds(10)) }
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }

            let cancelled = ContinuousClock.now
            while kill(pid.value, 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
            #expect(cancelled.duration(to: .now) < .seconds(10))
        }
    }

    @Test("后台命令结束后能查到退出码和日志")
    func backgroundCommandReportsItsExitCode() async throws {
        try await withClient { client in
            let started = try await ExecuteSSHCommandTool().execute(
                arguments: ["command": "echo working; sleep 0.5; exit 7", "is_destructive": false, "background": true],
                sshClient: client
            ).output
            let log = String(try #require(started.firstMatch(of: /log_path: (\S+)/)).output.1)

            let poll = try await PollBackgroundCommandTool().execute(
                arguments: ["log_path": log, "wait_seconds": 60],
                sshClient: client
            ).output
            #expect(poll.contains("status=exited\nexit_code=7\n"))
            #expect(poll.contains("working"))

            _ = try await runShell("rm -f \(log)* \(log.replacing(".log", with: ".pid"))")
        }
    }

    @Test("`execute` 失败时说明原因")
    func executeErrorIncludesTheReason() async throws {
        try await withClient { client in
            let error = await #expect(throws: SSHError.self) {
                _ = try await client.execute(command: "echo 'no such file' >&2; exit 2")
            }
            #expect(error == .commandFailed("Exit code: 2. no such file"))
        }
    }

    @Test("断线重连后，任务手里的客户端继续可用")
    func reconnectingClientFollowsTheNewConnection() async throws {
        try await withFixture { fixture, _ in
            let client = ReconnectingSSHClient(manager: fixture.manager, serverID: fixture.server.id)
            _ = try await client.run(command: "true", timeout: 10) { _ in }

            await fixture.ssh.dropConnections()
            let result = try await client.run(command: "echo back", timeout: 10) { _ in }
            #expect(result.output == "back\n")
        }
    }

    @Test("没有连接也没有在重连时，马上报未连接")
    func liveClientFailsWithoutAConnection() async throws {
        let manager = SSHSessionManager()
        await #expect(throws: SSHError.notConnected) {
            _ = try await manager.liveClient(for: UUID())
        }
    }

    // MARK: - 装配

    private func withFixture(_ body: (LoopbackSSHFixture, NIOSSHClient) async throws -> Void) async throws {
        let fixture = try await LoopbackSSHFixture()
        try await fixture.connectAccepting()
        let client = try #require(fixture.manager.getClient(for: fixture.server.id))
        try await body(fixture, client)
        await fixture.tearDown()
    }

    private func withClient(_ body: (NIOSSHClient) async throws -> Void) async throws {
        try await withFixture { _, client in try await body(client) }
    }
}

@Suite("命令输出缓冲")
struct CommandOutputBufferTests {
    @Test("不超限时原样返回")
    func keepsShortOutput() {
        var buffer = CommandOutputBuffer()
        buffer.append(Array("你好\n".utf8))
        buffer.append(Array("world".utf8))
        #expect(buffer.text == "你好\nworld")
        #expect(buffer.recentText == "你好\nworld")
    }

    @Test("超限时保留开头和结尾，注明省略的字节数")
    func dropsTheMiddle() {
        var buffer = CommandOutputBuffer()
        let limit = CommandOutputBuffer.headLimit + CommandOutputBuffer.tailLimit
        buffer.append(Array("BEGIN".utf8))
        for _ in 0..<100 { buffer.append([UInt8](repeating: UInt8(ascii: "m"), count: 10_000)) }
        buffer.append(Array("END".utf8))

        #expect(buffer.text.hasPrefix("BEGIN"))
        #expect(buffer.text.hasSuffix("END"))
        #expect(buffer.text.contains("[\(1_000_008 - limit) bytes omitted]"))
        #expect(buffer.recentText.utf8.count == CommandOutputBuffer.recentLimit)
    }

    @Test("截断点落在多字节字符中间时不出现乱码")
    func cutsBetweenCharacters() {
        var buffer = CommandOutputBuffer()
        buffer.append(Array(String(repeating: "汉", count: 200_000).utf8))
        #expect(!buffer.text.contains("\u{FFFD}"))
        #expect(!buffer.recentText.contains("\u{FFFD}"))
    }

    @Test("回车重写的行只保留最后一次", arguments: [
        ("10%\r50%\r100%\ndone\n", "100%\ndone\n"),
        ("a\r\nb\r\n", "a\nb\n"),
        ("plain\n", "plain\n"),
    ])
    func resolvesCarriageReturns(input: String, expected: String) {
        #expect(input.resolvingCarriageReturns() == expected)
    }
}
