/// 文件说明：RemoteCommandSupervisorTests，验证超时包装脚本的真实执行结果与超时判定。
import Testing
@testable import ConchTalk
import Foundation

@Suite("RemoteCommandSupervisor")
struct RemoteCommandSupervisorTests {
    @Test("超时被夹到 1...600")
    func clampTimeout() {
        #expect(RemoteCommandSupervisor.clamp(0) == 1)
        #expect(RemoteCommandSupervisor.clamp(30) == 30)
        #expect(RemoteCommandSupervisor.clamp(5_000) == 600)
        #expect(RemoteCommandSupervisor.clamp(.nan) == 30)
    }

    @Test("包装时把超时夹到上限")
    func wrapClampsTimeout() {
        let command = RemoteCommandSupervisor.wrap(command: "true", pidFile: "/tmp/x.pid", timeout: 5_000)
        #expect(command.hasSuffix(" 600"))
    }

    @Test("只有退出码和标记同时出现才算监督超时")
    func timeoutResultRequiresMarker() {
        #expect(RemoteCommandSupervisor.isTimeoutResult(
            exitCode: 124,
            stdout: "",
            stderr: RemoteCommandSupervisor.timeoutMarker
        ))
        #expect(!RemoteCommandSupervisor.isTimeoutResult(exitCode: 124, stdout: "done", stderr: ""))
        #expect(!RemoteCommandSupervisor.isTimeoutResult(
            exitCode: 1,
            stdout: "",
            stderr: RemoteCommandSupervisor.timeoutMarker
        ))
    }

    // MARK: - 真正执行脚本

    /// 输出通道要等所有持有它的进程退出才会关闭，SSH 以此判断命令结束。
    /// 计时进程曾经占着输出通道，让每条命令都等满超时才返回。
    @Test("命令结束后立即返回，不等到超时")
    func finishedCommandReturnsImmediately() async throws {
        let result = try await run("sleep 0.2; echo out; echo err >&2; exit 3", timeout: 8)
        #expect(result.output == "out\nerr\n")
        #expect(result.exitCode == 3)
        #expect(result.elapsed < .seconds(4))
    }

    @Test("命令结束后不在服务器上留下计时进程")
    func finishedCommandLeavesNoTimer() async throws {
        // 用不常见的秒数，只匹配本测试启动的计时进程
        _ = try await run("sleep 0.2", timeout: 23)
        let leftovers = try await runShell("ps -axo command | grep '^sleep 23$' || true")
        #expect(leftovers.output == "")
    }

    @Test("引号、变量和换行原样传给命令")
    func commandIsPassedVerbatim() async throws {
        let result = try await run("NAME=\"it's\"\nprintf '%s|%s' \"$NAME\" '$HOME'", timeout: 8)
        #expect(result.output == "it's|$HOME")
        #expect(result.exitCode == 0)
    }

    /// 没有 `setsid` 的服务器（macOS、BusyBox）走按父子关系查找的路径，本机正好是这种环境。
    @Test("超时后结束命令，并带上标记和退出码")
    func timeoutKillsCommand() async throws {
        let result = try await run("echo started; sh -c 'sleep 30'; echo finished", timeout: 1)
        #expect(result.elapsed < .seconds(6))
        #expect(result.output == "started\n\(RemoteCommandSupervisor.timeoutMarker)\n")
        #expect(RemoteCommandSupervisor.isTimeoutResult(
            exitCode: Int(result.exitCode), stdout: result.output, stderr: ""
        ))
    }

    private func run(_ command: String, timeout: TimeInterval) async throws -> ShellResult {
        try await runShell(RemoteCommandSupervisor.wrap(
            command: command,
            pidFile: RemoteCommandSupervisor.pidFilePath(token: UUID().uuidString),
            timeout: timeout
        ))
    }
}
