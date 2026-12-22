/// 文件说明：SpecialToolHandler，处理需要用户选择或有特殊结果的工具。
import Foundation

/// AgentConnectionAnswer：用户对「连接编码代理」的选择。
nonisolated struct AgentConnectionAnswer: Sendable {
    /// 告诉模型的结果。
    let output: String
    /// 用户已经转到直接对话，这次运行到此为止。
    var endsRun = false
}

/// SpecialToolHandler：
/// 处理不在远端执行的工具：请用户选择、解析结果。消息的记录和界面回调由主循环负责。
nonisolated enum SpecialToolHandler {

    // MARK: - suggest_agent_connection

    /// 处理 `suggest_agent_connection` 工具调用。
    /// - Parameters:
    ///   - toolCall: AI 发起的工具调用。
    ///   - callback: 向用户展示代理连接建议并等待决策的回调。
    static func handleSuggestAgentConnection(
        toolCall: ToolCall,
        callback: @Sendable (_ preferredAgent: String?, _ cwd: String?) async -> AgentConnectionResult
    ) async -> AgentConnectionAnswer {
        let args = (try? toolCall.decodedArguments()) ?? [:]
        let cwd = (args["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        switch await callback(args["agent"] as? String, cwd) {
        case .confirmed:
            return AgentConnectionAnswer(
                output: "User confirmed and switched to direct conversation mode with coding agent. Session paused.",
                endsRun: true
            )
        case .cancelled:
            return AgentConnectionAnswer(output: "User cancelled agent connection. Continue helping the user normally.")
        case .unsupported:
            return AgentConnectionAnswer(output: "This agent is not available on the server or does not support ACP protocol. Agent connection is only possible via ACP — there is no alternative method. Inform the user that this agent cannot be connected, and suggest they install or configure the agent with ACP support on the server. Do NOT call suggest_agent_connection again for this agent.")
        case .customPath:
            return AgentConnectionAnswer(output: "User wants to specify a custom working directory path. Ask the user which directory they want to open the coding agent in. After they provide the path, call suggest_agent_connection again with the 'cwd' parameter set to the user's specified path.")
        }
    }

    // MARK: - activate_skill

    /// 若 `activate_skill` 执行成功，构造对应的 skillLoaded 系统消息（否则返回 nil）。
    /// 把工具特定的输出解析从通用 agentic loop 中抽离（职责单一）；解析失败记 debug 日志，
    /// 而非旧实现里 `try?` 的完全静默——若 skill 工具改了输出格式，至少能在日志里看到。
    static func skillLoadedMessage(forToolName toolName: String, output: String) -> Message? {
        guard toolName == "activate_skill" else { return nil }
        guard let data = output.data(using: .utf8) else { return nil }
        do {
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                #if DEBUG
                print("[SpecialToolHandler] activate_skill 输出不是 JSON 对象，跳过 skillLoaded")
                #endif
                return nil
            }
            // status 非 activated（如激活失败）或缺 displayName 时不插入 skillLoaded（属正常分支）
            guard json["status"] as? String == "activated",
                  let displayName = json["displayName"] as? String else {
                return nil
            }
            return Message(role: .system, content: displayName, systemMessageType: .skillLoaded)
        } catch {
            #if DEBUG
            print("[SpecialToolHandler] activate_skill 输出 JSON 解析失败: \(error)")
            #endif
            return nil
        }
    }
}
