/// 文件说明：LocalShell，在测试里用本机 /bin/sh 真正执行脚本。
import Foundation

nonisolated struct ShellResult: Sendable {
    let output: String
    let exitCode: Int32
    let elapsed: Duration
}

/// 执行脚本并一直读到输出通道关闭，与 SSH 判断命令结束的方式相同。
/// 模拟器里的测试进程就是 macOS 进程，可以直接启动 /bin/sh。
@concurrent
nonisolated func runShell(_ script: String) async throws -> ShellResult {
    var pipeEnds: [Int32] = [0, 0]
    guard pipe(&pipeEnds) == 0 else { throw POSIXError(.EMFILE) }
    defer { close(pipeEnds[0]) }

    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_adddup2(&actions, pipeEnds[1], STDOUT_FILENO)
    posix_spawn_file_actions_adddup2(&actions, pipeEnds[1], STDERR_FILENO)
    posix_spawn_file_actions_addclose(&actions, pipeEnds[0])
    posix_spawn_file_actions_addclose(&actions, pipeEnds[1])

    // 子进程会继承调用线程的信号掩码，而调度线程屏蔽了 TERM，脚本里的 `kill` 会因此失效
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    var noSignals = sigset_t()
    sigemptyset(&noSignals)
    posix_spawnattr_setsigmask(&attributes, &noSignals)
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGMASK))

    let arguments: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sh"), strdup("-c"), strdup(script), nil]
    let environment: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin"), nil]
    defer { (arguments + environment).forEach { free($0) } }

    let start = ContinuousClock.now
    var pid: pid_t = 0
    let spawnError = posix_spawn(&pid, "/bin/sh", &actions, &attributes, arguments, environment)
    close(pipeEnds[1])
    guard spawnError == 0 else { throw POSIXError(POSIXErrorCode(rawValue: spawnError) ?? .EINVAL) }

    let data = FileHandle(fileDescriptor: pipeEnds[0], closeOnDealloc: false).readDataToEndOfFile()
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    return ShellResult(
        output: String(decoding: data, as: UTF8.self),
        exitCode: (status >> 8) & 0xff,
        elapsed: ContinuousClock.now - start
    )
}
