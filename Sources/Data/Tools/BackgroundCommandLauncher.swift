/// 文件说明：BackgroundCommandLauncher，把长命令脱离 SSH 会话放到后台执行并写入日志。
import Foundation

/// BackgroundCommandLauncher：
/// 生成脱离 SSH 通道的启动脚本，以及只允许读取本目录日志的轮询脚本。
/// 远程进程自行保活；前台 agent 任务若还在跑，现有 Live Activity 会继续显示当前步骤。
nonisolated enum BackgroundCommandLauncher {
    /// 后台日志与 PID 的固定目录。轮询工具拒绝这个目录以外的路径。
    static let directory = "/tmp/conchtalk-bg"
    /// 单次轮询最多返回的行数。
    static let maxTailLines = 200
    /// 未指定行数时返回的尾部行数。
    static let defaultTailLines = 80

    /// 为一轮后台命令分配日志与 PID 路径。
    static func paths(token: String = UUID().uuidString) -> (log: String, pid: String) {
        (log: "\(directory)/\(token).log", pid: "\(directory)/\(token).pid")
    }

    /// 把行数夹到 1...200。
    static func clampTailLines(_ lines: Int) -> Int {
        min(maxTailLines, max(1, lines))
    }

    /// 是否是本工具创建的日志路径（拒绝 `..` 和其他目录）。
    static func isManagedLogPath(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(directory + "/"), !trimmed.hasSuffix("/") else { return false }
        let rest = trimmed.dropFirst(directory.count + 1)
        return !rest.isEmpty && !rest.contains("..") && !rest.contains("/")
    }

    /// 命令结束后写入退出码的文件，与日志放在一起。
    private static func exitCodePath(forLog logPath: String) -> String { logPath + ".exit" }

    /// 启动脚本。参数依次为命令、日志、PID 文件、退出码文件、`runner`、`recordPID`。
    /// 不用 `nohup`：macOS 的 `nohup` 在 SSH 会话里会报 "can't detach from console" 并拒绝执行。
    private static let launcher = """
        mkdir -p "${2%/*}"
        rm -f "$3"
        trap "" HUP
        detach=
        if command -v setsid >/dev/null 2>&1; then detach=setsid; fi
        $detach sh -c "$5" sh "$1" "$3" "$4" "$6" > "$2" 2>&1 < /dev/null &
        i=0
        while [ "$i" -lt 50 ]; do
          [ -s "$3" ] && break
          i=$((i + 1))
          sleep 0.1
        done
        if [ ! -s "$3" ]; then
          echo "failed to start background command" >&2
          exit 1
        fi
        echo "pid=$(tr -cd 0-9 < "$3")"
        echo "log=$2"
        """

    /// 等命令结束后写下退出码，供轮询读取。
    private static let runner = #"sh -c "$4" sh "$1" "$2"; printf %s "$?" > "$3""#

    /// 记下 PID 后原地换成用户的命令，所以这个 PID 就是命令自己的，直接 `kill` 就能停掉它。
    private static let recordPID = #"printf %s "$$" > "$2"; exec sh -c "$1""#

    /// 让命令脱离 SSH 会话执行，标准输出和标准错误写入日志，立刻返回 PID。
    static func launchScript(command: String, logPath: String, pidPath: String) -> String {
        let arguments = [command, logPath, pidPath, exitCodePath(forLog: logPath), runner, recordPID]
        return "exec sh -c \(shellEscape(launcher)) sh " + arguments.map(shellEscape).joined(separator: " ")
    }

    /// 轮询脚本：报告进程是否还在、已结束时的退出码，并输出日志尾部。
    static func pollScript(logPath: String, pid: String?, tailLines: Int) -> String {
        let lines = clampTailLines(tailLines)
        let log = shellEscape(logPath)
        let exitCode = shellEscape(exitCodePath(forLog: logPath))
        let status: String
        if let pid {
            status = "if kill -0 \(pid) 2>/dev/null; then echo status=running; else echo status=exited; fi"
        } else {
            status = "echo status=unknown"
        }
        return """
        log=\(log)
        if [ ! -f "$log" ]; then echo status=missing; exit 0; fi
        if [ -s \(exitCode) ]; then echo status=exited; echo "exit_code=$(cat \(exitCode))"; else \(status); fi
        echo ---
        tail -n \(lines) "$log"
        """
    }
}
