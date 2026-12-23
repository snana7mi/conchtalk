/// 文件说明：LocalShell，在测试里用本机 /bin/sh 真正执行脚本。
import Foundation

nonisolated struct ShellResult: Sendable {
    let output: String
    let exitCode: Int32
    let elapsed: Duration
}

/// 启动 `/bin/sh -c script`，标准输出和标准错误写到指定的描述符，其他描述符都不继承。
/// 模拟器里的测试进程就是 macOS 进程，可以直接启动 /bin/sh。
nonisolated func spawnShell(_ script: String, stdout: Int32, stderr: Int32, home: String? = nil) throws -> pid_t {
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO)
    posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO)

    // 子进程会继承调用线程的信号掩码，而调度线程屏蔽了 TERM，脚本里的 `kill` 会因此失效
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    var noSignals = sigset_t()
    sigemptyset(&noSignals)
    posix_spawnattr_setsigmask(&attributes, &noSignals)
    // 测试并行执行，继承到别的命令的管道会让那条命令一直读不到结尾
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))

    let arguments: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sh"), strdup("-c"), strdup(script), nil]
    let variables = ["PATH=/usr/bin:/bin"] + (home.map { ["HOME=\($0)"] } ?? [])
    let environment: [UnsafeMutablePointer<CChar>?] = variables.map { strdup($0) } + [nil]
    defer { (arguments + environment).forEach { free($0) } }

    var pid: pid_t = 0
    let error = posix_spawn(&pid, "/bin/sh", &actions, &attributes, arguments, environment)
    guard error == 0 else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EINVAL) }
    return pid
}

/// 新建一个管道，返回（读端，写端）。
nonisolated func makePipe() throws -> (read: Int32, write: Int32) {
    var ends: [Int32] = [0, 0]
    guard pipe(&ends) == 0 else { throw POSIXError(.EMFILE) }
    return (ends[0], ends[1])
}

/// 等待子进程结束，返回退出码。被信号结束时与 shell 一样返回 128 + 信号值。
nonisolated func waitForExit(of pid: pid_t) -> Int32 {
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    let signal = status & 0x7f
    return signal == 0 ? (status >> 8) & 0xff : 128 + signal
}

/// 执行脚本并一直读到输出通道关闭。
@concurrent
nonisolated func runShell(_ script: String) async throws -> ShellResult {
    let output = try makePipe()
    defer { close(output.read) }
    let start = ContinuousClock.now
    let pid = try spawnShell(script, stdout: output.write, stderr: output.write)
    close(output.write)
    let data = FileHandle(fileDescriptor: output.read, closeOnDealloc: false).readDataToEndOfFile()
    return ShellResult(
        output: String(decoding: data, as: UTF8.self),
        exitCode: waitForExit(of: pid),
        elapsed: ContinuousClock.now - start
    )
}
