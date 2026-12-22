/// 文件说明：MessageBuilderReplyTests，验证一次模型回复的文字和多个调用如何合并成协议要求的格式。
import Foundation
import Testing
@testable import ConchTalk

@Suite("MessageBuilder replies")
struct MessageBuilderReplyTests {
    private func call(_ id: String, reply: String, configure: (inout ToolCall) -> Void = { _ in }) -> Message {
        var call = TestFixtures.makeToolCall(id: id, toolName: "read_file", arguments: ["path": "/\(id)"])
        call.responseID = reply
        configure(&call)
        return Message(role: .command, content: id, toolCall: call, toolOutput: "result \(id)")
    }

    private func roles(_ built: [[String: Any]]) -> [String] { built.compactMap { $0["role"] as? String } }

    @Test("先说的话和调用合在一条 assistant 消息里，全部结果紧跟其后")
    func textAndCalls() throws {
        let built = MessageBuilder.build(from: [
            Message(role: .user, content: "go"),
            Message(role: .assistant, content: "Checking."),
            call("a", reply: "1"), call("b", reply: "1"), call("c", reply: "2"),
        ])
        #expect(roles(built) == ["user", "assistant", "tool", "tool", "assistant", "tool"])
        #expect(built[1]["content"] as? String == "Checking.")
        #expect((built[1]["tool_calls"] as? [[String: Any]])?.compactMap { $0["id"] as? String } == ["a", "b"])
        #expect(built[4]["content"] is NSNull)
    }

    @Test("夹在同一次回复的调用中间的消息放到全部结果之后")
    func messageBetweenCalls() {
        let built = MessageBuilder.build(from: [
            Message(role: .user, content: "go"),
            call("a", reply: "1"),
            Message(role: .system, content: "", systemMessageType: .reconnected),
            call("b", reply: "1"),
        ])
        #expect(roles(built) == ["user", "assistant", "tool", "tool", "user"])
    }

    @Test("只给用户看的消息不发给模型")
    func hiddenMessages() {
        let built = MessageBuilder.build(from: [
            Message(role: .user, content: "go"),
            Message(role: .system, content: "boom", systemMessageType: .error),
            Message(role: .system, content: "skill", systemMessageType: .skillLoaded),
            Message(role: .assistant, content: "", isLoading: true),
        ])
        #expect(roles(built) == ["user"])
    }

    @Test("已经结束的轮次：换成自己生成的 ID，不带思考块和原始输出")
    func closedTurns() throws {
        let source = ProviderReplay.Source(format: "f", endpoint: "e", model: "m")
        func history() -> [Message] {
            [Message(role: .user, content: "go"), call("a", reply: "1") {
                $0.thinkingBlocks = [.thinking("t", signature: "s")]
                $0.replay = ProviderReplay(source: source, itemsJSON: Data(#"[{"x":1}]"#.utf8))
            }]
        }
        let open = MessageBuilder.build(from: history(), options: MessageBuilderOptions(replaySource: source))
        #expect(open[2]["tool_call_id"] as? String == "a")
        #expect(open[1][MessageBuilder.anthropicThinkingBlocksKey] != nil)
        #expect((open[1][MessageBuilder.providerItemsKey] as? [[String: Any]])?.first?["x"] as? Int == 1)

        for closed in [
            MessageBuilder.build(from: history(), options: MessageBuilderOptions(lastTurnIsOpen: false, replaySource: source)),
            MessageBuilder.build(from: history() + [Message(role: .user, content: "next")], options: MessageBuilderOptions(replaySource: source)),
        ] {
            let id = try #require(closed[2]["tool_call_id"] as? String)
            #expect(id.wholeMatch(of: /call_[0-9A-F]{24}/) != nil)
            #expect((closed[1]["tool_calls"] as? [[String: Any]])?.first?["id"] as? String == id)
            #expect(closed[1][MessageBuilder.anthropicThinkingBlocksKey] == nil)
            #expect(closed[1][MessageBuilder.providerItemsKey] == nil)
        }
    }

    @Test("可以让已经结束的轮次原样发回服务商给的 ID，调用和结果用同一个", arguments: [
        ("a1B2c3D4e", true),                                      // Mistral：正好 9 位
        ("functions.read_file:0", true),                          // Kimi K2
        ("call_00_0123456789abcdefghijklmnopqrstuv", true),       // 40 个字符
        ("chatcmpl-tool-0123456789abcdef0123456789abcdef", false), // 超过 OpenAI 的上限
        ("", false),
    ])
    func providerCallIDs(id: String, isKept: Bool) throws {
        let built = MessageBuilder.build(
            from: [Message(role: .user, content: "go"), call(id, reply: "1"), Message(role: .user, content: "next")],
            options: MessageBuilderOptions(keepsProviderCallIDs: true)
        )
        let sent = try #require((built[1]["tool_calls"] as? [[String: Any]])?.first?["id"] as? String)
        #expect(built[2]["tool_call_id"] as? String == sent)
        if isKept { #expect(sent == id) } else { #expect(sent.wholeMatch(of: /call_[0-9A-F]{24}/) != nil) }
    }

    @Test("换了协议、端点或模型以后不再发回原始输出")
    func replaySourceMismatch() {
        let source = ProviderReplay.Source(format: "f", endpoint: "e", model: "m")
        let history = [Message(role: .user, content: "go"), call("a", reply: "1") {
            $0.replay = ProviderReplay(source: source, itemsJSON: Data("[{}]".utf8))
        }]
        for other in [ProviderReplay.Source(format: "g", endpoint: "e", model: "m"), .init(format: "f", endpoint: "x", model: "m"), .init(format: "f", endpoint: "e", model: "n")] {
            let built = MessageBuilder.build(from: history, options: MessageBuilderOptions(replaySource: other))
            #expect(built[1][MessageBuilder.providerItemsKey] == nil)
        }
    }

    @Test("没传完的参数换成空对象；失败的结果带标记")
    func brokenArgumentsAndFailures() throws {
        let broken = ToolCall(id: "a", toolName: "write_file", argumentsJSON: Data(#"{"path":"#.utf8), explanation: "")
            .finished(ToolOutcome(status: .failed))
        let built = MessageBuilder.build(from: [
            Message(role: .user, content: "go"),
            Message(role: .command, content: "", toolCall: broken, toolOutput: "ERROR"),
            call("b", reply: "2"),
        ])
        let sent = try #require((built[1]["tool_calls"] as? [[String: Any]])?.first?["function"] as? [String: Any])
        #expect(sent["arguments"] as? String == "{}")
        #expect(built[2][MessageBuilder.failedResultKey] as? Bool == true)
        #expect(built[4][MessageBuilder.failedResultKey] == nil)
    }

    @Test("压缩时不能从一次回复中间切开")
    func splitPoints() {
        let messages = [
            Message(role: .user, content: "go"),
            Message(role: .assistant, content: "Checking."),
            call("a", reply: "1"), call("b", reply: "1"), call("c", reply: "2"),
        ]
        #expect((0...5).filter { MessageBuilder.splitsReply(at: $0, in: messages) } == [2, 3])
    }
}
