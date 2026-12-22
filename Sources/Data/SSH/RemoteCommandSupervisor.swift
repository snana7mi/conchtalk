/// 文件说明：RemoteCommandSupervisor，给远端命令加超时，到时只结束该命令启动的进程。
import Foundation

/// RemoteCommandSupervisor：
/// 生成远端包装脚本：命令结束就立即返回；到时则结束它启动的全部进程，SSH 连接保持不动。
nonisolated enum RemoteCommandSupervisor {
    /// 工具层允许的最短超时（秒）。
    static let minimumTimeout: TimeInterval = 1
    /// 工具层允许的最长超时（秒）。
    static let maximumTimeout: TimeInterval = 600
    /// 未指定超时时使用的秒数。
    static let defaultTimeout: TimeInterval = 30
    /// 包装脚本在确认超时后使用的退出码。
    static let timeoutExitCode = 124
    /// 写入标准错误、用来区分「用户命令自己退出 124」和「包装脚本杀进程」。
    static let timeoutMarker = "__CONCHTALK_TIMEOUT__"

    /// 把超时夹到 1...600 秒。非有限数值回落到默认值。
    static func clamp(_ timeout: TimeInterval) -> TimeInterval {
        guard timeout.isFinite else { return defaultTimeout }
        return min(maximumTimeout, max(minimumTimeout, timeout))
    }

    /// 本次命令用来记录进程组首领 PID 的临时文件。
    static func pidFilePath(token: String) -> String {
        "/tmp/conchtalk-\(token).pid"
    }

    /// 包装用户命令。超时后结束它启动的全部进程，并用标记 + 退出码通知调用方。
    /// - Parameters:
    ///   - command: 原始命令。
    ///   - pidFile: PID 文件绝对路径。
    ///   - timeout: 期望超时；会先夹紧。
    /// - Note: 包装脚本固定交给 `sh` 执行：sshd 用的是登录 shell，可能是 zsh 或 fish，语法不通用。
    ///   命令和脚本用环境变量传递，不放进进程参数，否则 `pgrep -f`、`ps | grep` 会找到包装进程自己。
    static func wrap(command: String, pidFile: String, timeout: TimeInterval) -> String {
        let seconds = max(1, Int(clamp(timeout).rounded(.up)))
        let variables = "\(commandVariable)=\(shellEscape(command)) \(scriptVariable)=\(shellEscape(script))"
        return "exec env \(variables) sh -c 'eval \"$\(scriptVariable)\"' conchtalk \(shellEscape(pidFile)) \(seconds)"
    }

    private static let commandVariable = "CONCHTALK_COMMAND"
    private static let scriptVariable = "CONCHTALK_SCRIPT"

    /// 换成实际执行用户命令的 shell。模型写的多半是 bash 语法，所以有 bash 就用 bash；
    /// 不读 `.bashrc`，登录 shell 已经读过，再读一次又慢又可能混进多余的输出。
    static let execUserShell = """
        if command -v bash >/dev/null 2>&1; then exec bash --norc -c "$1"; else exec sh -c "$1"; fi
        """

    /// 结束一条还在执行的命令，用户中途停止时用。命令已经结束、PID 文件已删除时什么也不做。
    static func stop(pidFile: String) -> String {
        "exec sh -c \(shellEscape(stopScript)) conchtalk \(shellEscape(pidFile))"
    }

    /// `$1` PID 文件。刚发出的命令可能还没写好 PID 文件，所以先等一秒。
    private static let stopScript = """
        [ -s "$1" ] || sleep 1
        target=$(tr -cd '0-9' < "$1" 2>/dev/null)
        [ -n "$target" ] || exit 0
        if kill -0 "-$target" 2>/dev/null; then
          targets=-$target
        else
          \(findProcessTree)
        fi
        kill -TERM $targets 2>/dev/null
        sleep 1
        kill -KILL $targets 2>/dev/null
        exit 0
        """

    /// 按父子关系找出 `$target` 启动的全部进程，结果放进 `$targets`。
    private static let findProcessTree = """
        targets=$({ ps -axo pid=,ppid= 2>/dev/null || ps -o pid,ppid; } | awk -v root="$target" '
          { parent[$1] = $2 }
          END { for (p in parent) { q = p; n = 0; while (q != root && (q in parent) && n++ < 64) q = parent[q]; if (q == root) print p } }')
        targets=${targets:-$target}
        """

    /// `$1` PID 文件、`$2` 秒数，命令在环境变量里，执行前先从环境里删掉。
    ///
    /// 计时进程必须把输出接到 /dev/null：SSH 要等所有持有输出通道的进程退出才算命令结束，
    /// 否则每条命令都会等满超时。命令先结束时由 trap 顺带结束 `sleep`，不在服务器上留进程；
    /// 计时到点后忽略 TERM，保证后面的 KILL 一定执行。
    ///
    /// 没有可用的 `setsid` 时（macOS、BusyBox）不能杀 `-PGID`，那会误伤当前 SSH 会话，
    /// 改为按父子关系找出命令启动的全部进程。
    private static let script = """
        pid=$1
        flag=$1.timedout
        rm -f "$pid" "$flag"
        start='printf %s "$$" > "$2"; \(execUserShell)'
        run='eval "unset \(commandVariable) \(scriptVariable); $\(commandVariable)"'
        if command -v setsid >/dev/null 2>&1 && setsid --wait true >/dev/null 2>&1; then
          use_group=1
          setsid --wait sh -c "$start" sh "$run" "$pid" &
        else
          use_group=0
          sh -c "$start" sh "$run" "$pid" &
        fi
        leader=$!
        (
          timer=
          trap '[ -z "$timer" ] || kill "$timer" 2>/dev/null; exit 0' TERM
          sleep "$2" &
          timer=$!
          wait "$timer"
          trap '' TERM
          echo 1 > "$flag"
          target=$(tr -cd '0-9' < "$pid" 2>/dev/null)
          if [ -z "$target" ]; then
            targets=$leader
          elif [ "$use_group" -eq 1 ]; then
            targets=-$target
          else
            \(findProcessTree)
          fi
          kill -TERM $targets
          sleep 1
          kill -KILL $targets
        ) < /dev/null > /dev/null 2>&1 &
        watcher=$!
        { wait "$leader"; rc=$?; } 2>/dev/null
        kill "$watcher" 2>/dev/null
        wait "$watcher" 2>/dev/null
        if [ -f "$flag" ]; then
          rm -f "$pid" "$flag"
          echo '\(timeoutMarker)' >&2
          exit \(timeoutExitCode)
        fi
        rm -f "$pid" "$flag"
        exit "$rc"
        """

    /// 从输出里去掉超时标记，它只用来通知 App。
    static func removingTimeoutMarker(from output: String) -> String {
        output.replacingOccurrences(of: timeoutMarker + "\n", with: "")
            .replacingOccurrences(of: timeoutMarker, with: "")
    }

    /// 仅当退出码与标记同时出现时，才把结果当成监督超时。
    static func isTimeoutResult(exitCode: Int, stdout: String, stderr: String) -> Bool {
        exitCode == timeoutExitCode
            && (stdout.contains(timeoutMarker) || stderr.contains(timeoutMarker))
    }
}
