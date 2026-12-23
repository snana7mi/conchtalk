/// 文件说明：OpenAIResponsesTests，验证 OpenAI Responses 接口的请求格式、流式解析和多步工具调用。
import Foundation
import Testing
@testable import ConchTalk

private func object(_ json: String) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
}

private func text(_ value: Any) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
}

private let source = ProviderReplay.Source(format: "openai-responses", endpoint: "https://api.example.com/v1", model: "test-model")

// MARK: - 请求

@Suite("OpenAI Responses request")
struct OpenAIResponsesRequestTests {
    private static let tool: [String: Any] = [
        "type": "function",
        "function": ["name": "read_file", "description": "Read a file", "parameters": ["type": "object"]] as [String: Any],
    ]

    private func body(
        _ messages: [[String: Any]] = [["role": "user", "content": "hi"]],
        strategy: any APIFormatStrategy = OpenAIResponsesFormatStrategy()
    ) throws -> [String: Any] {
        let data = try strategy.buildStreamingRequestBody(messages: messages, model: "test-model", toolDefinitions: [Self.tool])
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("对话不留在服务商那里；默认不指定推理力度；工具不用严格模式")
    func basics() throws {
        let body = try body([["role": "system", "content": "rules"], ["role": "user", "content": "hi"]])
        #expect(body["model"] as? String == "test-model")
        #expect(body["stream"] as? Bool == true)
        #expect(body["store"] as? Bool == false)
        #expect(body["include"] as? [String] == ["reasoning.encrypted_content"])
        #expect(try text(body["reasoning"]!) == #"{"summary":"auto"}"#)
        #expect(try text(body["input"]!) == #"[{"content":"rules","role":"system"},{"content":"hi","role":"user"}]"#)
        #expect(try text(body["tools"]!) == #"[{"description":"Read a file","name":"read_file","parameters":{"type":"object"},"strict":false,"type":"function"}]"#)
        #expect(body["temperature"] == nil && body["max_output_tokens"] == nil)

        let high = try self.body(strategy: OpenAIResponsesFormatStrategy(reasoningEffort: "high"))
        #expect((high["reasoning"] as? [String: Any])?["effort"] as? String == "high")
    }

    @Test("来自其他服务商的历史：由文字和工具调用重新组成")
    func rebuildsHistory() throws {
        let history = [
            Message(role: .user, content: "read it"),
            Message(role: .assistant, content: "Reading."),
            Message(role: .command, content: "", toolCall: TestFixtures.makeToolCall(id: "c1", toolName: "read_file", arguments: ["path": "/etc/hosts"]), toolOutput: "localhost", reasoningContent: "private"),
        ]
        let messages = MessageBuilder.build(from: history, options: MessageBuilderOptions())
        let input = try #require(try body(messages)["input"] as? [[String: Any]])
        #expect(input.map { $0["type"] as? String ?? $0["role"] as? String } == ["user", "assistant", "function_call", "function_call_output"])
        #expect(input[2]["call_id"] as? String == "c1" && input[2]["name"] as? String == "read_file")
        #expect((input[2]["arguments"] as? String)?.contains("hosts") == true)
        #expect(input[3]["call_id"] as? String == "c1" && input[3]["output"] as? String == "localhost")
        // 没有 id 时服务商不会去找对应的推理项
        #expect(input.allSatisfy { $0["id"] == nil })
        #expect(try !text(input).contains("private"))
    }

    @Test("后台请求：给推理留出余量，不发送 temperature")
    func nonStreaming() throws {
        let data = try OpenAIResponsesFormatStrategy(reasoningEffort: "high").buildNonStreamingRequestBody(
            messages: [["role": "user", "content": "sum up"]], model: "m", maxTokens: 1_000, temperature: 0.3, reasoningEffort: "none"
        )
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["max_output_tokens"] as? Int == 9_000)
        #expect(body["temperature"] == nil && body["stream"] == nil)
        #expect((body["reasoning"] as? [String: Any])?["effort"] as? String == "none")
    }

    @Test("非流式回复只取文字；没有文字时报错")
    func nonStreamingReply() throws {
        let strategy = OpenAIResponsesFormatStrategy()
        let reply = #"{"output":[{"type":"reasoning","summary":[{"text":"hm"}]},{"type":"message","content":[{"type":"output_text","text":" Done. "}]}]}"#
        #expect(try strategy.parseNonStreamingContent(from: Data(reply.utf8)) == "Done.")
        #expect(throws: AIServiceError.self) { try strategy.parseNonStreamingContent(from: Data(#"{"output":[{"type":"reasoning"}]}"#.utf8)) }
    }

    // MARK: 被拒绝的参数

    @Test("不接受的参数去掉后再发", arguments: [
        ("Your organization must be verified to generate reasoning summaries. [param: reasoning.summary]", #""summary""#),
        ("Unsupported parameter: 'reasoning.summary' is not supported with this model.", #""summary""#),
        ("Encrypted content is not supported with this model. [param: include]", #""include""#),
        ("Unsupported parameter: 'reasoning.effort' is not supported with this model.", #""effort""#),
        ("Unsupported value: 'high' is not supported with the 'x' model. [param: reasoning.effort]", #""effort""#),
    ])
    func dropsRejectedParameter(message: String, key: String) throws {
        let strategy = OpenAIResponsesFormatStrategy(reasoningEffort: "high")
        #expect(try text(body(strategy: strategy)).contains(key))
        let adjusted = try #require(strategy.adjusted(after: .apiError(statusCode: 400, message: message)))
        #expect(try !text(body(strategy: adjusted)).contains(key))
    }

    @Test("不能关闭推理的模型用最低力度；还不行就不指定")
    func effortFallback() throws {
        func effort(_ strategy: any APIFormatStrategy) throws -> String? {
            let data = try strategy.buildNonStreamingRequestBody(messages: [], model: "m", maxTokens: 10, temperature: nil, reasoningEffort: "none")
            let body = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return (body?["reasoning"] as? [String: Any])?["effort"] as? String
        }
        let error = AIServiceError.apiError(statusCode: 400, message: "Unsupported value: 'none' is not supported [param: reasoning.effort]")
        let low = try #require(OpenAIResponsesFormatStrategy().adjusted(after: error))
        #expect(try effort(low) == "low")
        let unset = try #require(low.adjusted(after: error))
        #expect(try effort(unset) == nil)
        #expect(unset.adjusted(after: error) == nil)
    }

    @Test("Chat Completions 的报错要求改用 Responses 时换过去，推理力度不变", arguments: [
        (400, "Function tools with reasoning_effort are not supported for gpt-5.6-sol in /v1/chat/completions. To use function tools, use /v1/responses or set reasoning_effort to 'none'."),
        (404, "This model is only supported in v1/responses and not in v1/chat/completions."),
    ])
    func switchesFromChatCompletions(status: Int, message: String) throws {
        let error = AIServiceError.apiError(statusCode: status, message: message)
        let strategy = try #require(OpenAIFormatStrategy(reasoningEffort: "high").adjusted(after: error) as? OpenAIResponsesFormatStrategy)
        #expect(strategy == OpenAIResponsesFormatStrategy(reasoningEffort: "high"))
    }

    @Test("与参数无关的错误不处理", arguments: [
        "The model 'x' does not exist", "No tool output found for function call call_1.",
        "The encrypted content for item rs_1 could not be verified.",
    ])
    func unrelatedErrors(message: String) {
        #expect(OpenAIResponsesFormatStrategy().adjusted(after: .apiError(statusCode: 400, message: message)) == nil)
    }
}

// MARK: - 流式回复

@Suite("OpenAIResponsesStreamParser")
struct OpenAIResponsesStreamParserTests {
    private func parse(_ events: [String], atEnd: Bool = true) throws -> (deltas: [StreamingDelta], isComplete: Bool) {
        var parser = OpenAIResponsesStreamParser(source: source)
        var deltas: [StreamingDelta] = []
        for event in events { deltas += try parser.handle(event: nil, json: object(event)) }
        let isComplete = parser.isComplete
        if atEnd { deltas += parser.finish() }
        return (deltas, isComplete)
    }

    private func calls(_ deltas: [StreamingDelta]) -> [ToolCall] {
        deltas.compactMap { if case .toolCall(let call) = $0 { call } else { nil } }
    }

    private func content(_ deltas: [StreamingDelta]) -> String {
        deltas.compactMap { if case .content(let text) = $0 { text } else { nil } }.joined()
    }

    private func reasoning(_ deltas: [StreamingDelta]) -> String {
        deltas.compactMap { if case .reasoning(let text) = $0 { text } else { nil } }.joined()
    }

    private static let reasoningItem = #"{"id":"rs_1","type":"reasoning","summary":[],"encrypted_content":"secret","status":null}"#
    private static let messageItem = #"{"id":"msg_1","type":"message","role":"assistant","status":"completed","phase":"commentary","content":[{"type":"output_text","text":"Reading."}]}"#
    private static let callItem = #"{"id":"fc_1","type":"function_call","call_id":"call_1","name":"read_file","arguments":"{\"path\":\"/a\",\"explanation\":\"look\"}","status":"completed"}"#

    @Test("推理、说明和工具调用；原始输出附在第一个调用上")
    func toolLoop() throws {
        let second = Self.callItem.replacingOccurrences(of: "_1", with: "_2")
        let result = try parse([
            #"{"type":"response.created","response":{"id":"resp_1"}}"#,
            #"{"type":"response.reasoning_summary_text.delta","output_index":0,"summary_index":0,"delta":"First"}"#,
            #"{"type":"response.reasoning_summary_text.delta","output_index":0,"summary_index":1,"delta":"Second"}"#,
            #"{"type":"response.output_item.done","output_index":0,"item":\#(Self.reasoningItem)}"#,
            #"{"type":"response.output_text.delta","output_index":1,"content_index":0,"delta":"Read"}"#,
            #"{"type":"response.output_text.delta","output_index":1,"content_index":0,"delta":"ing."}"#,
            #"{"type":"response.output_item.done","output_index":1,"item":\#(Self.messageItem)}"#,
            #"{"type":"response.output_item.added","output_index":2,"item":{"type":"function_call","call_id":"call_1","name":"read_file","arguments":""}}"#,
            #"{"type":"response.function_call_arguments.delta","output_index":2,"delta":"{\"path\""}"#,
            #"{"type":"response.output_item.done","output_index":2,"item":\#(Self.callItem)}"#,
            #"{"type":"response.output_item.done","output_index":3,"item":\#(second)}"#,
            #"{"type":"response.something_new","output_index":9}"#,
            #"{"type":"response.completed","response":{"id":"resp_1","status":"completed","output":[],"usage":{"input_tokens":9,"input_tokens_details":{"cached_tokens":4},"output_tokens":5}}}"#,
        ])
        #expect(result.isComplete)
        #expect(reasoning(result.deltas) == "First\n\nSecond")
        #expect(content(result.deltas) == "Reading.")
        let calls = calls(result.deltas)
        #expect(calls.map(\.id) == ["call_1", "call_2"])
        #expect(calls.map(\.responseID) == ["resp_1", "resp_1"])
        #expect(calls[0].explanation == "look" && !calls[0].isTruncated)
        #expect(calls[1].replay == nil)
        let replay = try #require(calls[0].replay)
        #expect(replay.source == source)
        #expect(replay.items.map { $0["type"] as? String } == ["reasoning", "message", "function_call", "function_call"])
        #expect(replay.items[0]["encrypted_content"] as? String == "secret")
        // null 会被有的服务商拒绝
        #expect(replay.items[0].keys.contains("status") == false)
        let usage = result.deltas.compactMap { if case .usage(let usage) = $0 { usage } else { nil } }
        #expect(usage == [StreamingTokenUsage(inputTokens: 9, outputTokens: 5, cacheReadInputTokens: 4)])
        guard case .done? = result.deltas.last else { Issue.record("Must end with done"); return }
    }

    @Test("加密的推理内容只在结束事件里才有；找不回来的推理项不带回")
    func reasoningItems() throws {
        let bare = #"{"id":"rs_1","type":"reasoning","summary":[]}"#
        let events = [
            #"{"type":"response.output_item.done","output_index":0,"item":\#(bare)}"#,
            #"{"type":"response.output_item.done","output_index":1,"item":\#(Self.callItem)}"#,
        ]
        let late = try parse(events + [#"{"type":"response.completed","response":{"output":[\#(Self.reasoningItem),\#(Self.callItem)]}}"#])
        #expect(calls(late.deltas).first?.replay?.items.first?["encrypted_content"] as? String == "secret")
        let missing = try parse(events + [#"{"type":"response.completed","response":{"output":[]}}"#])
        #expect(calls(missing.deltas).first?.replay?.items.map { $0["type"] as? String } == ["function_call"])
    }

    @Test("推理原文放在 content 或 summary 里的，都要带回", arguments: [
        #"{"type":"reasoning","summary":[],"content":[{"type":"reasoning_text","text":"why"}]}"#,
        #"{"type":"reasoning","summary":[{"type":"summary_text","text":"why"}]}"#,
    ])
    func plainReasoning(item: String) throws {
        let result = try parse([#"{"type":"response.completed","response":{"output":[\#(item),\#(Self.callItem)]}}"#])
        let replayed = try #require(calls(result.deltas).first?.replay?.items.first)
        #expect(try text(replayed) == text(object(item)))
    }

    @Test("几段回复之间空一行；拒绝回答的说明也显示")
    func separatesSections() throws {
        let result = try parse([
            #"{"type":"response.output_text.delta","output_index":0,"delta":"One."}"#,
            #"{"type":"response.output_text.delta","output_index":1,"delta":"Two."}"#,
            #"{"type":"response.refusal.delta","output_index":2,"delta":"No."}"#,
            #"{"type":"response.completed","response":{}}"#,
        ])
        #expect(content(result.deltas) == "One.\n\nTwo.\n\nNo.")
    }

    @Test("达到输出上限：文字后加说明，没写完的调用不执行、也不原样带回")
    func outputLimit() throws {
        let limit = #""incomplete_details":{"reason":"max_output_tokens"}"#
        let cutText = try parse([
            #"{"type":"response.output_text.delta","delta":"Half"}"#,
            #"{"type":"response.incomplete","response":{\#(limit)}}"#,
        ])
        #expect(content(cutText.deltas) == "Half" + OpenAIFormatStrategy.truncationNotice(hadText: true))

        let broken = Self.callItem.replacingOccurrences(of: #",\"explanation\":\"look\"}"#, with: "")
        let cutCall = try parse([#"{"type":"response.incomplete","response":{\#(limit),"output":[\#(broken)]}}"#])
        let call = try #require(calls(cutCall.deltas).first)
        #expect(call.isTruncated && call.replay == nil)
        #expect(content(cutCall.deltas).isEmpty)

        let filtered = try parse([#"{"type":"response.incomplete","response":{"incomplete_details":{"reason":"content_filter"}}}"#])
        #expect(content(filtered.deltas) == OpenAIResponsesStreamParser.refusalNotice)
    }

    @Test("中途断开：不算完整；没传完的调用标记为截断")
    func cutOff() throws {
        let result = try parse([
            #"{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call_1","name":"write_file","arguments":""}}"#,
            #"{"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\"path\":"}"#,
        ])
        #expect(!result.isComplete)
        let call = try #require(calls(result.deltas).first)
        #expect(call.isTruncated && call.replay == nil)
        #expect(String(decoding: call.argumentsJSON, as: UTF8.self) == #"{"path":"#)
    }

    @Test("错误事件的各种形式", arguments: [
        (#"{"type":"response.failed","response":{"error":{"code":"rate_limit_exceeded","message":"slow"}}}"#, 429, "slow"),
        (#"{"type":"response.failed","response":{"error":{"code":"context_length_exceeded","message":"Your input exceeds the context window of this model."}}}"#, 400, "Your input exceeds the context window of this model."),
        (#"{"type":"response.failed","response":{"error":null}}"#, 500, "Unknown stream error"),
        (#"{"type":"error","code":"server_error","message":"oops","param":null}"#, 500, "oops"),
        (#"{"type":"error","error":{"type":"insufficient_quota","message":"no money"}}"#, 402, "no money"),
        (#"{"error":{"message":"plain"}}"#, 500, "plain"),
    ])
    func errors(event: String, status: Int, message: String) throws {
        let result = try parse([event])
        guard case .error(AIServiceError.apiError(status, message))? = result.deltas.first, result.deltas.count == 1 else {
            Issue.record("Unexpected: \(result.deltas)")
            return
        }
    }

    @Test("端点忽略 stream 参数、一次返回完整回复")
    func nonStreamingReply() throws {
        let result = try parse([#"{"object":"response","id":"resp_1","status":"completed","output":[\#(Self.messageItem),\#(Self.callItem)]}"#])
        #expect(result.isComplete)
        #expect(content(result.deltas) == "Reading.")
        #expect(calls(result.deltas).map(\.id) == ["call_1"])
    }
}

// MARK: - 一次完整的请求

@Suite("OpenAI Responses requests end to end")
struct OpenAIResponsesExchangeTests {
    private static let call = #"{"id":"fc_1","type":"function_call","call_id":"call_1","name":"read_file","arguments":"{}"}"#
    private static let output = #"[{"id":"rs_1","type":"reasoning","summary":[],"encrypted_content":"secret"},\#(call)]"#
    private static let callReply = ScriptedAPI.Reply.http(body: ScriptedAPI.events([
        #"{"type":"response.completed","response":{"id":"resp_1","output":\#(output)}}"#,
    ], done: false))
    private static let textReply = ScriptedAPI.Reply.http(body: ScriptedAPI.events([
        #"{"type":"response.output_text.delta","delta":"Done."}"#, #"{"type":"response.completed","response":{}}"#,
    ], done: false))

    private func send(
        _ history: [Message], with executor: AIRequestExecutor, model: String = "test-model",
        strategy: any APIFormatStrategy = OpenAIResponsesFormatStrategy()
    ) async -> [StreamingDelta] {
        let config = AIRequestConfig(format: .openAIResponses, endpoint: "https://api.example.com/v1", apiKey: "k", modelName: model, strategy: strategy)
        let request = AIRequest(config: config, options: MessageBuilderOptions(config: config)) { MessageBuilder.build(from: history, options: $0) }
        let (stream, continuation) = AsyncStream<StreamingDelta>.makeStream()
        await executor.stream(request, toolDefinitions: [], to: continuation)
        continuation.finish()
        return await stream.reduce(into: []) { $0.append($1) }
    }

    private func steps(after deltas: [StreamingDelta]) throws -> [Message] {
        let calls = deltas.compactMap { if case .toolCall(let call) = $0 { call } else { nil } }
        return [Message(role: .user, content: "read")] + calls.map { Message(role: .command, content: "", toolCall: $0, toolOutput: "data") }
    }

    @Test("第二步带回上一步的原始输出；换了模型就重新组成")
    func replaysOutput() async throws {
        let api = ScriptedAPI([Self.callReply, Self.textReply, Self.textReply])
        let executor = AIRequestExecutor(session: api.session)
        let history = try steps(after: await send([Message(role: .user, content: "read")], with: executor))
        _ = await send(history, with: executor)
        _ = await send(history, with: executor, model: "other-model")

        let inputs = try api.requests.map { try #require($0["input"] as? [[String: Any]]) }
        #expect(try text(inputs[1]) == text([
            ["role": "user", "content": "read"],
        ] + (JSONSerialization.jsonObject(with: Data(Self.output.utf8)) as! [[String: Any]]) + [
            ["type": "function_call_output", "call_id": "call_1", "output": "data"],
        ]))
        #expect(inputs[2].map { $0["type"] as? String } == [nil, "function_call", "function_call_output"])
        #expect(inputs[2][1]["id"] == nil)
    }

    @Test("推理内容失效时去掉再发")
    func dropsInvalidReasoning() async throws {
        let rejected = ScriptedAPI.Reply.http(status: 400, body: #"{"error":{"code":"invalid_encrypted_content","message":"The encrypted content for item rs_1 could not be verified."}}"#)
        let api = ScriptedAPI([Self.callReply, rejected, Self.textReply])
        let executor = AIRequestExecutor(session: api.session)
        let history = try steps(after: await send([Message(role: .user, content: "read")], with: executor))
        let deltas = await send(history, with: executor)
        guard case .content("Done.")? = deltas.first else { Issue.record("Unexpected: \(deltas)"); return }
        let last = try #require(api.requests.last?["input"] as? [[String: Any]])
        #expect(last.map { $0["type"] as? String } == [nil, "function_call", "function_call_output"])
    }

    @Test("模型只能用 Responses 时自动改用，之后直接用；被拒绝过的参数也不再发送")
    func remembersWhatWorks() async throws {
        let api = ScriptedAPI([
            .http(status: 404, body: #"{"error":{"message":"This model is only supported in v1/responses and not in v1/chat/completions."}}"#),
            .http(status: 400, body: #"{"error":{"message":"Encrypted content is not supported with this model.","param":"include"}}"#),
            Self.textReply, Self.textReply,
        ])
        let executor = AIRequestExecutor(session: api.session)
        let question = [Message(role: .user, content: "hi")]
        _ = await send(question, with: executor, strategy: OpenAIFormatStrategy())
        _ = await send(question, with: executor, strategy: OpenAIFormatStrategy())
        #expect(api.paths == ["/v1/chat/completions", "/v1/responses", "/v1/responses", "/v1/responses"])
        #expect(api.requests.map { $0["include"] != nil } == [false, true, false, false])
    }
}
