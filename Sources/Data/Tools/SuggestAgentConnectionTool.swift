/// 文件说明：SuggestAgentConnectionTool，AI 建议连接编码代理时的客户端拦截工具。
import Foundation

/// SuggestAgentConnectionTool：
/// 当 AI 判断用户需要连接编码代理时，调用此工具触发客户端弹出确认弹窗。
/// 用户确认后进入直连对话模式。
/// 该工具不直接执行，而是在 agentic loop 中被拦截处理。
nonisolated struct SuggestAgentConnectionTool: ToolProtocol, @unchecked Sendable {
    let name = "suggest_agent_connection"
    let description = """
        Open a dialog where the user can connect directly to a coding agent on this server, \
        such as Claude Code, Codex, OpenCode, Gemini CLI, GitHub Copilot, Cursor or Grok Build. \
        Call it right away when the user asks to use a coding agent: the app itself detects \
        installed agents and lets the user browse for a working directory, so no commands are needed first. \
        Pass 'cwd' only when the user named a directory. This is the only way to connect; do not suggest \
        SSH commands or running the agent's CLI instead. Not for Docker: use execute_ssh_command for docker exec.
        """

    let parametersSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "agent": [
                "type": "string",
                "description": "Preferred agent: its name under 'ACP Agents' in the server profile, or the name the user called it (optional, user can pick from available agents)"
            ] as [String: String],
            "reason": [
                "type": "string",
                "description": "Brief reason for suggesting agent connection, in the user's language"
            ] as [String: String],
            "cwd": [
                "type": "string",
                "description": "Working directory path extracted from user's conversation context (absolute path on the remote server). Only for coding agents."
            ] as [String: String],
        ] as [String: Any],
        "required": [] as [String]
    ]

    /// suggest_agent_connection 始终安全（由客户端拦截，不实际执行远端命令）。
    func validateSafety(arguments: [String: Any]) -> SafetyLevel {
        .safe
    }

    /// 此工具在 agentic loop 中被拦截，不应直接执行。
    func execute(arguments: [String: Any], sshClient: SSHClientProtocol) async throws -> ToolExecutionResult {
        ToolExecutionResult(output: "ERROR: suggest_agent_connection should be intercepted by the client, not executed directly.", isSuccess: false)
    }
}
