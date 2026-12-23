/// 文件说明：StandInProcess，在本机真正启动一个代替代理的进程，检查断开时哪些进程会被结束。
import Foundation
@testable import ConchTalk

/// StandInProcess：
/// 运行临时文件夹里的一个小脚本，它再启动一个子进程，然后一直等着，两分钟后自己结束。
/// 路径每次都不同，本机上不会有别的进程用到它。
nonisolated final class StandInProcess: Sendable {
    /// 两个进程运行同一个 `path`，命令行就完全一样，像用户自己也开了一个代理。
    static func makeScript() throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("conchtalk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("agent").path
        try Data("#!/bin/sh\nsleep 120 &\necho $! > \"$0.$$\"\nwait\n".utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    static func removeScript(_ path: String) {
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: path).deletingLastPathComponent())
    }

    let script: String
    let identity: RemoteAgentProcess.Identity
    /// 脚本启动的子进程。
    let child: pid_t
    private let hasExited = LockedBox(false)

    init(script path: String) async throws {
        script = path
        let null = open("/dev/null", O_WRONLY)
        defer { close(null) }
        let pid = try spawnShell("exec \(shellEscape(path)) acp", stdout: null, stderr: null)
        child = try await Self.child(of: pid, script: path)
        let started = try await runShell("LC_ALL=C TZ=UTC0 ps -o lstart= -p \(pid)").output
        identity = .init(pid: pid, startTime: started.split(whereSeparator: \.isWhitespace).joined(separator: "_"))
    }

    /// 等脚本启动子进程，返回子进程的进程号。
    static func child(of pid: pid_t, script path: String) async throws -> pid_t {
        while true {
            // 读到换行才算写完
            if let text = try? String(contentsOfFile: "\(path).\(pid)", encoding: .utf8), text.hasSuffix("\n"),
               let child = pid_t(text.dropLast()) { return child }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// 脚本或它的子进程是否还在。本进程是脚本的父进程，要由这里取走退出状态，进程号才会释放。
    var isRunning: Bool {
        let exited = hasExited.withValue { exited in
            if !exited { exited = waitpid(identity.pid, nil, WNOHANG) != 0 }
            return exited
        }
        return !exited || kill(child, 0) == 0
    }

    /// 等它结束，最多等 `limit`。返回是否已经结束。
    func hasEnded(within limit: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        while isRunning {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    /// 测试结束时收拾。脚本还没退出时子进程一定还是它的，结束子进程后脚本自己退出。
    func stop() {
        hasExited.withValue { exited in
            guard !exited, waitpid(identity.pid, nil, WNOHANG) == 0 else { return }
            kill(child, SIGTERM)
            waitpid(identity.pid, nil, 0)
            exited = true
        }
    }
}
