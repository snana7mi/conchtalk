/// 文件说明：RemoteAgentProcess，认准本次会话在服务器上启动的代理进程，断开时只结束它和它启动的进程。
import Foundation
import NIOCore
import os
@preconcurrency import Citadel

/// RemoteAgentProcess：
/// 代理启动前先在输出里报告自己的进程号和启动时间，断开时凭这两项结束它。
/// 不按名字或命令行查找：用户可能在同一台服务器上自己开着同一个代理。
/// 没收到报告，或者进程号已经属于别的进程，就什么也不结束。服务器上不留文件。
nonisolated final class RemoteAgentProcess: Sendable {
    /// 进程号会被重复使用，加上启动时间才能确定是同一个进程。
    struct Identity: Equatable, Sendable {
        let pid: Int32
        let startTime: String
    }

    private struct State {
        var isLaunched = false
        var isEnding = false
    }

    /// 启动命令发出后，最多等多久收到报告。shell 加载用户配置可能要几秒。
    private static let reportLimit: Duration = .seconds(10)
    /// 断开时最多让调用方等多久。
    private static let closingLimit: Duration = .seconds(3)

    /// 每次启动都不同，终端回显和启动脚本的输出不会被当成报告。
    private let marker = "conchtalk-agent-\(UUID().uuidString)"
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let reports: AsyncStream<Identity>
    private let reportContinuation: AsyncStream<Identity>.Continuation

    init() {
        (reports, reportContinuation) = AsyncStream.makeStream()
    }

    // MARK: - 启动

    /// 在登录 shell 里启动代理的命令：先报告，再执行 `command`。`command` 以 `exec` 开头时进程号和启动时间不变。
    ///
    /// 两层 `sh` 各有用处：
    /// - 外层替换登录 shell，代理退出后不会有 shell 把后面的 JSON 当命令执行。
    ///   代理被信号结束时它正常退出，SSH 通道随之正常关闭，其余退出码原样传回。
    /// - 内层让代理有自己的进程号。`.bashrc` 放到后台的程序是登录 shell 的子进程，不能算作代理启动的。
    ///
    /// 报告写不出去说明通道已经关闭，这时不再启动代理。
    func startCommand(for command: String) -> String {
        let startTime = "cut -d\" \" -f22 /proc/$$/stat 2>/dev/null || LC_ALL=C TZ=UTC0 ps -o lstart= -p $$"
        // 先换行：前面可能有没换行的提示符
        let report = #"printf "\n\#(marker) %s %s\n" "$$" "$(\#(startTime))" || exit; "#
        return #"exec sh -c 'sh -c "$1"; exit $(($? > 128 ? 0 : $?))' conchtalk "# + shellEscape(report + command)
    }

    /// 发出启动命令。已经要求结束时抛出错误，代理不再启动。
    func launch(_ startLine: String, through stdin: TTYStdinWriter) async throws {
        let isEnding = state.withLock { state in
            state.isLaunched = !state.isEnding
            return state.isEnding
        }
        if isEnding { throw CancellationError() }
        try await stdin.write(ByteBuffer(string: startLine + "\n"))
    }

    /// 这一行是代理的报告时记下来并返回 true，它不属于代理的输出。
    func takeReport(_ line: String) -> Bool {
        let fields = line.split(separator: " ")
        guard fields.count >= 2, fields[0] == marker, let pid = Int32(fields[1]) else { return false }
        let startTime = fields.dropFirst(2).joined(separator: "_")
        if pid > 1, !startTime.isEmpty {
            reportContinuation.yield(Identity(pid: pid, startTime: startTime))
        }
        reportContinuation.finish()
        return true
    }

    /// 通道已经关闭，不会再有报告。
    func outputEnded() {
        reportContinuation.finish()
    }

    // MARK: - 结束

    /// 结束代理。启动命令还没发出就不再启动；已经发出就等代理报告，等不到时什么也不做。
    func end(using sshClient: SSHClient) async {
        let isLaunched = state.withLock { state in
            state.isEnding = true
            return state.isLaunched
        }
        guard isLaunched, let agent = await reportedIdentity(), sshClient.isConnected else { return }
        do {
            _ = try await sshClient.executeCommand(Self.endCommand(for: agent))
        } catch {
            // 清理失败不阻断断连流程（SSH 连接可能已断开）
            print("[RemoteAgentProcess] Failed to end agent \(agent.pid): \(error)")
        }
    }

    /// 代理报告的进程号和启动时间。通道关闭或等得太久时返回 nil。
    func reportedIdentity() async -> Identity? {
        let limit = Task { [reportContinuation] in
            try? await Task.sleep(for: Self.reportLimit)
            reportContinuation.finish()
        }
        defer { limit.cancel() }
        for await agent in reports { return agent }
        return nil
    }

    /// 等收尾做完。服务器反应慢时不久等，调用方的任务已经取消时不等；收尾会自己继续。
    static func wait(for closing: Task<Void, Never>) async {
        let (finished, continuation) = AsyncStream<Void>.makeStream()
        Task {
            await closing.value
            continuation.finish()
        }
        let limit = Task {
            try? await Task.sleep(for: closingLimit)
            continuation.finish()
        }
        for await _ in finished {}
        limit.cancel()
    }

    static func endCommand(for agent: Identity) -> String {
        "exec sh -c \(shellEscape(endScript)) conchtalk \(agent.pid) \(shellEscape(agent.startTime))"
    }

    /// `$1` 进程号、`$2` 启动时间，两项都对得上才是当初启动的进程。
    ///
    /// 先记下代理和它启动的全部进程，立即返回，让 App 接着请代理自己退出；其余在服务器后台完成：
    /// 一秒后还在的发 TERM，再过五秒还在的发 KILL，每次发信号之前都重新核对。
    /// 第一秒里多看几次：代理退出前可能又启动了别的进程，它一退出就分不清那是谁启动的了。
    /// 只给单个进程发信号，不用进程组：组里可能有用户自己的程序。
    /// 已经和代理脱离父子关系的后台服务（例如代理启动的 tmux 服务器）找不到，留着不动。
    static let endScript = #"""
        case $1 in ''|0*|*[!0-9]*|??????????*) exit 0 ;; esac
        [ "$1" -gt 1 ] && [ -n "$2" ] || exit 0
        known=$1:$2
        processes() {
          if [ -r /proc/self/stat ]; then
            cat /proc/[0-9]*/stat 2>/dev/null | awk '{ id = $1; sub(/^.*\) /, ""); print id, $2, $20 }'
          else
            LC_ALL=C TZ=UTC0 ps -ax -o pid= -o ppid= -o lstart= | awk '{ print $1, $2, $3 "_" $4 "_" $5 "_" $6 "_" $7 }'
          fi
        }
        refresh() {
          known=$(processes | awk -v known="$known" '
            BEGIN { n = split(known, item, " "); for (i = 1; i <= n; i++) ours[item[i]] = 1 }
            { parent[$1] = $2; name[$1] = $1 ":" $3 }
            END {
              for (id in parent) {
                at = id; steps = 0
                while (!(name[at] in ours) && (at in parent) && steps++ < 64) at = parent[at]
                if (name[at] in ours) printf "%s ", name[id]
              }
            }')
          [ -n "$known" ]
        }
        signal() {
          for process in $known; do
            id=${process%%:*}
            case $id in ''|0*|*[!0-9]*|??????????*) continue ;; esac
            [ "$id" -gt 1 ] && kill "-$1" "$id" 2>/dev/null
          done
        }
        refresh || exit 0
        (
          for look in 1 2 3 4 5; do
            sleep 0.2 2>/dev/null || sleep 1
            refresh || exit 0
          done
          signal TERM
          for second in 1 2 3 4 5; do
            sleep 1
            refresh || exit 0
          done
          signal KILL
        ) < /dev/null > /dev/null 2>&1 &
        exit 0
        """#
}
