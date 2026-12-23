/// 文件说明：PollBackgroundCommandTool，查看后台命令的存活状态并返回日志尾部。
import Foundation

/// PollBackgroundCommandTool：
/// 只读取 `/tmp/conchtalk-bg/` 下由 execute_ssh_command 后台模式创建的日志。
/// 不另起 iOS 后台任务；agent 任务仍在跑时，现有 Live Activity 会显示这次调用的说明。
nonisolated struct PollBackgroundCommandTool: ToolProtocol, @unchecked Sendable {
    static let toolName = "poll_background_command"

    let name = PollBackgroundCommandTool.toolName
    let description = """
        Poll a command started with execute_ssh_command background=true. \
        Pass the log_path (and pid when you have it) from that result. \
        Returns whether it is still running, its exit code once it has finished, and the tail of the log. \
        Set wait_seconds to wait for it to finish instead of polling in quick succession or running sleep.
        """

    let parametersSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "log_path": [
                "type": "string",
                "description": "Log file path returned when the background command started. Must be under /tmp/conchtalk-bg/.",
            ] as [String: String],
            "pid": [
                "type": "string",
                "description": "Optional numeric pid returned when the background command started.",
            ] as [String: String],
            "wait_seconds": [
                "type": "integer",
                "description": "Wait up to this many seconds, from 0 to 120, for the command to finish; returns as soon as it does. Defaults to 0.",
            ] as [String: Any],
            "tail_lines": [
                "type": "integer",
                "description": "How many log lines to return, from 1 to 200. Defaults to 80.",
            ] as [String: Any],
            "explanation": [
                "type": "string",
                "description": "A brief explanation of why you are polling, in the user's language",
            ] as [String: String],
        ] as [String: Any],
        "required": ["log_path", "explanation"],
    ]

    /// 只读托管日志，默认可自动执行。敏感路径仍要确认。
    func validateSafety(arguments: [String: Any]) -> SafetyLevel {
        let path = arguments["log_path"] as? String ?? ""
        if ReadFilePolicy.isSensitivePath(path) { return .needsConfirmation }
        return .safe
    }

    func executionTimeLimit(arguments: [String: Any]) -> TimeInterval {
        commandTimeout(arguments) + SSHSessionManager.reconnectAllowance
    }

    private func commandTimeout(_ arguments: [String: Any]) -> TimeInterval {
        TimeInterval(waitSeconds(arguments) + 30)
    }

    private func waitSeconds(_ arguments: [String: Any]) -> Int {
        min(BackgroundCommandLauncher.maxWaitSeconds, max(0, ToolArguments.int(arguments["wait_seconds"]) ?? 0))
    }

    /// 读取日志尾部并报告进程状态。
    func execute(arguments: [String: Any], sshClient: SSHClientProtocol) async throws -> ToolExecutionResult {
        guard let rawPath = arguments["log_path"] as? String else {
            throw ToolError.missingParameter("log_path")
        }
        let logPath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard BackgroundCommandLauncher.isManagedLogPath(logPath) else {
            throw ToolError.invalidArguments("log_path must be a file under \(BackgroundCommandLauncher.directory)/")
        }
        // 模型有时把 pid 写成数字
        let pid = ToolArguments.int(arguments["pid"]).map(String.init)
            ?? (arguments["pid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pid, !pid.isEmpty, pid.range(of: #"^\d+$"#, options: .regularExpression) == nil {
            throw ToolError.invalidArguments("pid must be numeric")
        }
        let lines = BackgroundCommandLauncher.clampTailLines(
            ToolArguments.int(arguments["tail_lines"]) ?? BackgroundCommandLauncher.defaultTailLines
        )
        let command = BackgroundCommandLauncher.pollScript(
            logPath: logPath,
            pid: (pid?.isEmpty == false) ? pid : nil,
            tailLines: lines,
            waitSeconds: waitSeconds(arguments)
        )
        let output = try await sshClient.execute(command: command, timeout: commandTimeout(arguments), reclaimOnTimeout: true)
        return ToolExecutionResult(output: output)
    }
}
