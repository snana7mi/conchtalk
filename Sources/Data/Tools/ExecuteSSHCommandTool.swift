/// 文件说明：ExecuteSSHCommandTool，提供通用远端命令执行能力并内置风险分级。
import Foundation

/// ExecuteSSHCommandTool：
/// 作为通用工具执行任意 SSH 命令，通过模式匹配与白名单策略
/// 对高风险命令做拦截或二次确认。
nonisolated struct ExecuteSSHCommandTool: ToolProtocol, @unchecked Sendable {
    let name = "execute_ssh_command"
    let description = """
        Execute a shell command on the remote server, with bash when it is installed and sh otherwise. \
        The result gives the exit code, the duration, and stdout and stderr together, so do not add echo $?, 2>&1 or 2>/dev/null. A redirection always asks the user for approval. \
        For file operations, prefer specialized tools: \
        read_file for reading, write_file for writing, edit_file for editing, \
        grep/glob for searching. \
        Set is_destructive to true for write/modify/delete/restart operations, \
        false for read-only commands (ls, cat, ps, df, etc.). \
        Optional timeout is seconds, clamped to 1...600 (default 30). On timeout the remote process group is killed and the SSH connection stays up. \
        Set background to true for a command that may take over a minute: it is detached from the session, output goes to a log file, and the call returns immediately. \
        Then follow it with poll_background_command.
        """

    let parametersSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "command": [
                "type": "string",
                "description": "The shell command to execute on the remote server.",
            ] as [String: String],
            "explanation": [
                "type": "string",
                "description": "A brief explanation of what this command does, in the user's language",
            ] as [String: String],
            "is_destructive": [
                "type": "boolean",
                "description": "Whether this command modifies server state (write/delete/restart operations). Read-only commands like ls, cat, ps should be false.",
            ] as [String: String],
            "timeout": [
                "type": "integer",
                "description": "Optional timeout in seconds, clamped to 1...600. Defaults to 30. Ignored when background is true.",
                "minimum": 1,
                "maximum": 600,
            ] as [String: Any],
            "background": [
                "type": "boolean",
                "description": "If true, detach the command, write stdout and stderr to a log file, and return the pid and log path immediately. Use poll_background_command to tail the log.",
            ] as [String: String],
        ] as [String: Any],
        "required": ["command", "explanation", "is_destructive"],
    ]

    // MARK: - Safety Validation

    /// 评估命令风险级别并决定是否需要确认。
    /// - Parameter arguments: 工具入参，至少包含 `command` 与 `is_destructive`。
    /// - Returns: 命令安全级别（safe / needsConfirmation / forbidden）。
    /// - Note: 不信任 AI 自报的 `is_destructive`。分级交给 CommandHardening：
    ///   包装器与破坏性子命令/标志不会因为首词在白名单里就自动放行。
    func validateSafety(arguments: [String: Any]) -> SafetyLevel {
        let level = commandSafety(arguments: arguments)
        // 后台模式会留下进程和日志文件，只读命令也要确认。
        if ToolArguments.bool(arguments["background"]), level == .safe {
            return .needsConfirmation
        }
        return level
    }

    /// 按命令文本分级，不看 background。分级交给 CommandHardening，
    /// 包装器与破坏性子命令/标志不会因为首词在白名单里就自动放行。
    private func commandSafety(arguments: [String: Any]) -> SafetyLevel {
        let command = (arguments["command"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let isDestructive = arguments["is_destructive"] as? Bool ?? true
        return CommandHardening.classifyCommand(command, isDestructive: isDestructive)
    }

    /// 命令自己有时限，从发出去之后才开始算，这里再留出重连的时间。
    func executionTimeLimit(arguments: [String: Any]) -> TimeInterval {
        commandTimeout(arguments) + SSHSessionManager.reconnectAllowance
    }

    func execute(arguments: [String: Any], sshClient: SSHClientProtocol) async throws -> ToolExecutionResult {
        try await execute(arguments: arguments, sshClient: sshClient, onOutput: { _ in })
    }

    /// 在远端执行命令并返回输出、退出码和耗时。
    /// 前台命令使用有上界的超时，超时只结束该命令启动的进程。后台命令立刻返回日志路径。
    func execute(
        arguments: [String: Any],
        sshClient: SSHClientProtocol,
        onOutput: @escaping @Sendable (String) async -> Void
    ) async throws -> ToolExecutionResult {
        guard let command = arguments["command"] as? String else {
            throw ToolError.missingParameter("command")
        }
        if ToolArguments.bool(arguments["background"]) {
            let paths = BackgroundCommandLauncher.paths()
            let script = BackgroundCommandLauncher.launchScript(
                command: command,
                logPath: paths.log,
                pidPath: paths.pid
            )
            let output = try await sshClient.execute(command: script, timeout: 20, reclaimOnTimeout: false)
            return ToolExecutionResult(output: """
                Background command started.
                log_path: \(paths.log)
                pid_file: \(paths.pid)
                \(output)
                Use poll_background_command with log_path and pid to tail the log. \
                The process is detached, so it keeps running after this call returns. \
                Do not start a second copy of the same command while this one is running.
                """)
        }

        let result = try await sshClient.run(command: command, timeout: commandTimeout(arguments), onOutput: onOutput)
        var output = result.output.resolvingCarriageReturns()
        if let note = result.ending.note {
            output += (output.isEmpty || output.hasSuffix("\n") ? "" : "\n") + "[\(note)]"
        }
        let outcome = ToolOutcome(result)
        return ToolExecutionResult(output: output, isSuccess: !outcome.isFailure, outcome: outcome)
    }

    private func commandTimeout(_ arguments: [String: Any]) -> TimeInterval {
        RemoteCommandSupervisor.clamp(
            ToolArguments.timeInterval(arguments["timeout"]) ?? RemoteCommandSupervisor.defaultTimeout
        )
    }
}

private extension RemoteCommandResult.Ending {
    /// 退出码和状态表达不了的情况，附在输出末尾告诉模型。
    nonisolated var note: String? {
        switch self {
        case .killed(let signal): "terminated by signal \(signal)"
        case .timedOut(stopped: false): "the server did not confirm that the command was stopped; it may still be running"
        default: nil
        }
    }
}

private extension ToolOutcome {
    nonisolated init(_ result: RemoteCommandResult) {
        switch result.ending {
        case .exited(let code):
            self.init(status: (code ?? 0) == 0 ? .succeeded : .failed, exitCode: code)
        case .killed:
            self.init(status: .failed)
        case .timedOut:
            self.init(status: .timedOut)
        case .connectionLost:
            self.init(status: .connectionLost)
        }
        duration = result.duration
    }
}
