/// 文件说明：ScriptedCodex，代替服务器上的 Codex，按预先写好的剧本应答，用来测试一轮对话的各种结局。
import Foundation
@testable import ConchTalk

/// ScriptedCodex：
/// 握手照常应答，之后每个 turn/start 依次用一段剧本。缺了必填字段的请求会被拒绝，和真的 Codex 一样。
/// 剧本可以分成几部分：每说完一部分就请用户批准一条命令，App 答复以后才接着说，测试借此控制先后。
nonisolated final class ScriptedCodex: Sendable {
    /// 参数是请求的 ID，回复时要带上。
    typealias Script = @Sendable (_ request: Int) -> [[CodexLine]]

    private let turns: LockedBox<[Script]>
    private let interrupts: LockedBox<[Script]>
    private let threadStart: @Sendable (_ request: Int) -> CodexLine
    private let upcoming = LockedBox<[[CodexLine]]>([])
    private let received = LockedBox<[(method: String, params: [String: Any])]>([])

    /// - Parameter interrupts: 对 turn/interrupt 的应答，用完以后照常停下那一轮。
    init(
        turns: [Script],
        interrupts: [Script] = [],
        threadStart: @escaping @Sendable (_ request: Int) -> CodexLine = {
            .reply($0, #"{"thread":{"id":"thread-1"},"model":"gpt-5.5","reasoningEffort":"high"}"#)
        }
    ) {
        self.turns = LockedBox(turns)
        self.interrupts = LockedBox(interrupts)
        self.threadStart = threadStart
    }

    /// 收到的 turn/start 和 turn/interrupt，按先后顺序。
    var turnRequests: [(method: String, params: [String: Any])] {
        received.value.filter { $0.method.hasPrefix("turn/") }
    }

    func reply(to line: String) -> LoopbackSSHServer.AgentReply {
        // 第一行是启动命令，不是 JSON
        guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            return .init(lines: [])
        }
        // 没有 method 的是 App 对审批的答复
        guard let method = message["method"] as? String else { return .init(lines: nextPart()) }

        let id = message["id"] as? Int ?? 0
        let params = message["params"] as? [String: Any] ?? [:]
        received.withValue { $0.append((method, params)) }

        switch method {
        case "model/list":
            return say(.reply(id, #"{"data":[{"id":"gpt-5.5-mini","displayName":"Mini","isDefault":true},{"id":"gpt-5.5","displayName":"5.5"}]}"#))
        case "collaborationMode/list":
            return say(.reply(id, #"{"data":[{"name":"Plan","mode":"plan","model":null,"reasoning_effort":"medium"},{"name":"Default","mode":"default","model":null,"reasoning_effort":null}]}"#))
        case "thread/start":
            return say(threadStart(id))
        case "turn/start":
            if let mode = params["collaborationMode"], ((mode as? [String: Any])?["settings"] as? [String: Any])?["model"] as? String == nil {
                return say(.refusal(id, "Invalid request: expected struct CollaborationMode"))
            }
            let script = turns.withValue { $0.isEmpty ? { [[.refusal($0, "script exhausted")]] } : $0.removeFirst() }
            return perform(script(id))
        case "turn/interrupt":
            guard let turn = params["turnId"] as? String else {
                return say(.refusal(id, "Invalid request: missing field `turnId`"))
            }
            let script = interrupts.withValue { $0.isEmpty ? { [[.reply($0), .completed(turn, status: "interrupted")]] } : $0.removeFirst() }
            return perform(script(id))
        default:
            return say(.reply(id))
        }
    }

    private func say(_ line: CodexLine) -> LoopbackSSHServer.AgentReply {
        .init(lines: [line.json])
    }

    private func perform(_ parts: [[CodexLine]]) -> LoopbackSSHServer.AgentReply {
        upcoming.set(parts)
        return .init(lines: nextPart())
    }

    private func nextPart() -> [String] {
        upcoming.withValue { parts in
            guard !parts.isEmpty else { return [] }
            let part = parts.removeFirst()
            return (parts.isEmpty ? part : part + [.approvalRequest]).map(\.json)
        }
    }
}

/// CodexLine：Codex 写出的一行消息，字段取自 `codex app-server generate-json-schema`（0.145.0）。
nonisolated struct CodexLine: Sendable {
    let json: String

    static func reply(_ request: Int, _ result: String = "{}") -> CodexLine {
        CodexLine(json: #"{"id":\#(request),"result":\#(result)}"#)
    }

    static func refusal(_ request: Int, _ message: String) -> CodexLine {
        CodexLine(json: #"{"id":\#(request),"error":{"code":-32600,"message":\#(quoted(message))}}"#)
    }

    /// 接受了 turn/start。
    static func accepted(_ request: Int, turn: String) -> CodexLine {
        .reply(request, #"{"turn":\#(object(turn, status: "inProgress", reason: nil))}"#)
    }

    static func started(_ turn: String) -> CodexLine {
        .notification("turn/started", #"{"threadId":"thread-1","turn":\#(object(turn, status: "inProgress", reason: nil))}"#)
    }

    static func said(_ text: String) -> CodexLine {
        .notification("item/agentMessage/delta", #"{"threadId":"thread-1","turnId":"turn-1","itemId":"message-1","delta":\#(quoted(text))}"#)
    }

    static func ran(_ command: String) -> CodexLine {
        let item = #"{"type":"commandExecution","id":"command-1","command":\#(quoted(command)),"status":"completed","aggregatedOutput":"active","exitCode":0,"durationMs":5}"#
        return .notification("item/completed", #"{"threadId":"thread-1","turnId":"turn-1","item":\#(item)}"#)
    }

    static func error(_ message: String, willRetry: Bool, turn: String = "turn-1", thread: String = "thread-1") -> CodexLine {
        .notification("error", #"{"threadId":"\#(thread)","turnId":"\#(turn)","willRetry":\#(willRetry),"error":\#(failure(message))}"#)
    }

    static func completed(_ turn: String, status: String = "completed", reason: String? = nil, thread: String = "thread-1") -> CodexLine {
        .notification("turn/completed", #"{"threadId":"\#(thread)","turn":\#(object(turn, status: status, reason: reason))}"#)
    }

    fileprivate static let approvalRequest = CodexLine(
        json: #"{"id":"approval","method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","turnId":"turn-1","itemId":"command-1","startedAtMs":1,"command":"true","cwd":"/tmp"}}"#
    )

    private static func notification(_ method: String, _ params: String) -> CodexLine {
        CodexLine(json: #"{"method":"\#(method)","params":\#(params)}"#)
    }

    private static func object(_ turn: String, status: String, reason: String?) -> String {
        #"{"id":"\#(turn)","items":[],"itemsView":"notLoaded","status":"\#(status)","error":\#(reason.map(failure) ?? "null"),"startedAt":1,"completedAt":null,"durationMs":null}"#
    }

    private static func failure(_ message: String) -> String {
        #"{"message":\#(quoted(message)),"codexErrorInfo":"other","additionalDetails":null}"#
    }

    private static func quoted(_ text: String) -> String {
        (try? JSONEncoder().encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }
}
