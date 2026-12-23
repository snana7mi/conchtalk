/// 文件说明：PCCStreamingTests，用假模型驱动真实的 `LanguageModelSession`，验证交给上层的内容。不联网。
import Testing
@testable import ConchTalk
import Foundation
import FoundationModels

/// 按给定步骤输出的假模型。
@available(iOS 27.0, macOS 27.0, *)
private nonisolated struct ScriptedModel: LanguageModel {
    enum Step: Sendable {
        case text(String)
        case thinking(String)
        /// 工具调用的一段参数。`group` 不同的调用分属不同的条目。
        case call(group: String, id: String, arguments: String)
        case failure(any Error)
        /// 停一下，让前面的内容先形成快照。
        case pause
    }

    struct Executor: LanguageModelExecutor {
        struct Configuration: Hashable, Sendable {}
        typealias Model = ScriptedModel

        init(configuration: Configuration) {}

        nonisolated(nonsending) func respond(
            to request: LanguageModelExecutorGenerationRequest,
            model: ScriptedModel,
            streamingInto channel: LanguageModelExecutorGenerationChannel
        ) async throws {
            for step in model.steps {
                switch step {
                case .text(let text):
                    await channel.send(.response(entryID: "answer", action: .appendText(text, tokenCount: 1)))
                case .thinking(let text):
                    await channel.send(.reasoning(entryID: "thoughts", action: .appendText(text, tokenCount: 1)))
                case .call(let group, let id, let arguments):
                    await channel.send(.toolCalls(entryID: group, action: .toolCall(
                        id: id, name: "execute_ssh_command", action: .appendArguments(arguments, tokenCount: 1)
                    )))
                case .failure(let error):
                    throw error
                case .pause:
                    try await Task.sleep(for: .milliseconds(30))
                }
            }
        }
    }

    let steps: [Step]
    var capabilities: LanguageModelCapabilities { LanguageModelCapabilities([.toolCalling]) }
    var executorConfiguration: Executor.Configuration { .init() }
}

@Suite("PCC 流式回复")
struct PCCStreamingTests {
    /// 收到的内容，写成便于比较的文字。
    @available(iOS 27.0, macOS 27.0, *)
    private func received(_ steps: [ScriptedModel.Step], history: [[String: Any]] = Self.earlierTurn) async throws -> [String] {
        let tools = PCCToolProxy.proxies(fromOpenAIDefinitions: [["type": "function", "function": [
            "name": "execute_ssh_command",
            "description": "Run a command",
            "parameters": ["type": "object", "properties": ["command": ["type": "string"]], "required": ["command"]],
        ] as [String: Any]]])
        let session = LanguageModelSession(
            model: ScriptedModel(steps: steps),
            tools: tools,
            transcript: Transcript(entries: PCCTranscriptMapper.transcriptEntries(
                instructions: "You manage a server.",
                toolDefinitions: tools.map { Transcript.ToolDefinition(tool: $0) },
                messages: history
            ))
        )
        let (stream, continuation) = AsyncStream.makeStream(of: StreamingDelta.self)
        await PCCAIService.stream(session, prompt: "How full is the disk?", reasoningLevel: nil, to: continuation)
        continuation.finish()

        var texts: [String] = []
        var responseIDs: Set<String?> = []
        for await delta in stream {
            switch delta {
            case .content(let text): texts.append(text)
            case .reasoning(let text): texts.append("thinking: \(text)")
            case .toolCall(let call):
                responseIDs.insert(call.responseID)
                texts.append("\(call.isTruncated ? "cut off" : "run"): \(try call.decodedArguments()["command"] as? String ?? "?")")
            case .done: texts.append("done")
            case .error(let error): texts.append("error: \(error)")
            case .retrying, .usage: break
            }
        }
        #expect(responseIDs.count <= 1, "同一次回复里的调用要有同一个 responseID")
        return texts
    }

    /// 已经执行过一条命令的历史。
    private nonisolated static var earlierTurn: [[String: Any]] {
        [
            ["role": "user", "content": "Delete the old logs"],
            ["role": "assistant", "content": NSNull(), "tool_calls": [[
                "id": "OLD", "type": "function",
                "function": ["name": "execute_ssh_command", "arguments": #"{"command":"rm -rf /var/log/old"}"#],
            ] as [String: Any]]],
            ["role": "tool", "tool_call_id": "OLD", "content": "done"],
            ["role": "assistant", "content": "Deleted."],
        ]
    }

    @Test("交回模型这次要执行的命令，不是历史里执行过的")
    func reportsCallsOfThisReply() async throws {
        guard #available(iOS 27.0, macOS 27.0, *) else { return }
        let steps: [ScriptedModel.Step] = [
            .text("Let me check."),
            .call(group: "a", id: "N1", arguments: #"{"comm"#),
            .call(group: "a", id: "N1", arguments: #"and":"df -h"}"#),
            .call(group: "a", id: "N2", arguments: #"{"command":"uptime"}"#),
            .call(group: "b", id: "N3", arguments: #"{"command":"free -m"}"#),
        ]
        let expected = ["Let me check.", "run: df -h", "run: uptime", "run: free -m", "done"]
        #expect(try await received(steps) == expected)
        #expect(try await received(steps, history: []) == expected)
    }

    @Test("没说话就直接调用工具时，思考内容也交出，而且只交一次")
    func reportsThinkingBeforeCalls() async throws {
        guard #available(iOS 27.0, macOS 27.0, *) else { return }
        let thinking = ScriptedModel.Step.thinking("The disk may be full.")
        let call = ScriptedModel.Step.call(group: "a", id: "N1", arguments: #"{"command":"df -h"}"#)
        #expect(try await received([thinking, call]) == ["thinking: The disk may be full.", "run: df -h", "done"])
        let spoken = try await received([thinking, .text("Let me check."), call])
        #expect(spoken == ["thinking: The disk may be full.", "Let me check.", "run: df -h", "done"])
    }

    @Test("命令还没写完回复就结束：标记为截断，上层不会执行")
    func marksCutOffCalls() async throws {
        guard #available(iOS 27.0, macOS 27.0, *) else { return }
        let steps: [ScriptedModel.Step] = [
            .call(group: "a", id: "N1", arguments: #"{"command":"uptime"}"#),
            .call(group: "a", id: "N2", arguments: #"{"command":"rm -rf /srv/data"#),
        ]
        #expect(try await received(steps) == ["run: uptime", "cut off: rm -rf /srv/data", "done"])
    }

    @Test("没有调用工具时，只交出正文")
    func reportsText() async throws {
        guard #available(iOS 27.0, macOS 27.0, *) else { return }
        #expect(try await received([.text("Half full.")]) == ["Half full.", "done"])
    }

    @Test("一个表情分几段到达时，后面的正文也完整")
    func keepsTextAfterSplitEmoji() async throws {
        guard #available(iOS 27.0, macOS 27.0, *) else { return }
        let pieces = ["\u{26A0}", "\u{FE0F} 会删除 1", "\u{FE0F}\u{20E3} \u{1F469}\u{200D}", "\u{1F4BB} \u{1F1EF}", "\u{1F1F5} 的日志"]
        let texts = try await received(pieces.flatMap { [.text($0), .pause] })
        #expect(texts.last == "done")
        #expect(texts.dropLast().joined() == "⚠️ 会删除 1️⃣ 👩‍💻 🇯🇵 的日志")
    }

    @Test("中途失败时只交出错误，不执行收到一半的调用")
    func reportsFailures() async throws {
        guard #available(iOS 27.0, macOS 27.0, *) else { return }
        let soon = Date(timeIntervalSinceNow: 20)
        let failures: [(any Error, PCCFailure)] = [
            (PrivateCloudComputeLanguageModel.Error.networkFailure(.init(debugDescription: "net")), .networkFailure),
            (PrivateCloudComputeLanguageModel.Error.serviceUnavailable(.init(debugDescription: "down")), .serviceUnavailable),
            (LanguageModelError.rateLimited(.init(resetDate: soon, debugDescription: "slow down")), .rateLimited(resetDate: soon)),
            (LanguageModelError.timeout(.init(debugDescription: "late")), .timeout),
            // 实际的超时和服务器错误多半没有公开的类型
            (untypedModelError(cause: "com.apple.GenerativeFunctionsFoundation.GenerativeError", 5_040_000), .timeout),
            (untypedModelError(cause: "ModelManagerServices.ModelManagerError", 1001), .serviceUnavailable),
            // 任务没有停止，是系统中断了请求
            (CancellationError(), .serviceUnavailable),
        ]
        for (error, failure) in failures {
            let failed = try await received([.call(group: "a", id: "N1", arguments: #"{"command":"rm -rf /tmp/a"#), .failure(error)])
            #expect(failed == ["error: \(PCCServiceError(failure: failure))"])
        }
    }

    @Test("回复是空的，或者调用读不懂：报告为没法用的回复，可以重试")
    func reportsUnusableReplies() async throws {
        guard #available(iOS 27.0, macOS 27.0, *) else { return }
        let unusable = "error: \(PCCServiceError(failure: .unusableReply))"
        #expect(try await received([]) == [unusable])
        #expect(try await received([.text("")]) == [unusable])
        #expect(try await received([.thinking("Hm.")]) == [unusable])
        #expect(try await received([.thinking("Hm."), .text("")]) == ["thinking: Hm.", unusable])
        #expect(try await received([.call(group: "a", id: "N1", arguments: "df -h")]) == [unusable])
        // 什么都没说时，不同版本的系统报的错误不一样，这是另一种
        for thoughts in [[], [Transcript.Entry.reasoning(.init(segments: [.text(.init(content: "Hm."))]))]] {
            let empty = LanguageModelError.unsupportedTranscriptContent(.init(unsupportedContent: thoughts, debugDescription: "empty"))
            #expect(PCCAIService.failure(from: empty) == .unusableReply)
        }
        let malformed = untypedModelError(cause: "com.apple.GenerativeFunctionsFoundation.GenerativeError", 12_010_000)
        #expect(PCCAIService.failure(from: malformed) == .unusableReply)
    }
}

/// 没有公开类型的错误，和系统给出的写法一样。
nonisolated func untypedModelError(cause domain: String, _ code: Int) -> NSError {
    NSError(domain: "FoundationModels.LanguageModelError", code: -1, userInfo: [
        NSMultipleUnderlyingErrorsKey: [NSError(domain: domain, code: code)],
    ])
}
