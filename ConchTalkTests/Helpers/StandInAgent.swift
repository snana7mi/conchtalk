/// 文件说明：StandInAgent，代替服务器上的 Claude Code、Codex 或 ACP 代理应答，供直连模式的测试使用。
import Foundation
@testable import ConchTalk

/// StandInAgent：
/// 完成握手后，每收到一条提示就把 `answer` 逐段说完，再结束这一轮。
/// `exits` 为真时不结束这一轮，说完直接退出，相当于代理进程中途崩溃。
nonisolated struct StandInAgent: Sendable {
    let type: AgentType
    let answer: [String]
    var exits = false

    func reply(to line: String) -> LoopbackSSHServer.AgentReply {
        // 第一行是启动命令，不是 JSON
        guard let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            return .init(lines: [])
        }
        let method = request["method"] as? String
        let id = request["id"] as? Int ?? 0

        switch (type, method) {
        case (.claude, _) where line.contains("cost"):
            // 连接时 App 先发 /cost 触发初始化
            return .init(lines: [#"{"type":"system","subtype":"init","session_id":"s1"}"#, #"{"type":"result","subtype":"success"}"#])
        case (.claude, _):
            return turn(end: #"{"type":"result","subtype":"success"}"#) {
                #"{"type":"assistant","message":{"content":[{"type":"text","text":"\#($0)"}]}}"#
            }

        case (.codex, "turn/start"):
            return turn(
                begin: #"{"id":\#(id),"result":{}}"#,
                end: #"{"method":"turn/completed","params":{"turn":{"status":"completed"}}}"#
            ) {
                #"{"method":"item/agentMessage/delta","params":{"delta":"\#($0)"}}"#
            }
        case (.codex, _):
            return .init(lines: [#"{"id":\#(id),"result":{"thread":{"id":"t1"}}}"#])

        case (_, "session/prompt"):
            return turn(end: #"{"jsonrpc":"2.0","id":\#(id),"result":{"stopReason":"end_turn"}}"#) {
                #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\#($0)"}}}}"#
            }
        default:
            return .init(lines: [#"{"jsonrpc":"2.0","id":\#(id),"result":{"protocolVersion":1,"agentCapabilities":{},"sessionId":"s1"}}"#])
        }
    }

    private func turn(begin: String? = nil, end: String, say: (String) -> String) -> LoopbackSSHServer.AgentReply {
        .init(lines: [begin].compactMap { $0 } + answer.map(say) + (exits ? [] : [end]), exits: exits)
    }
}
