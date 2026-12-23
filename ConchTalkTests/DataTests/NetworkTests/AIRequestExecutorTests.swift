/// 文件说明：AIRequestExecutorTests，验证 AI 请求的重试、写法修正与断线处理。
import Foundation
import Testing
@testable import ConchTalk

@Suite("AIRequestExecutor")
struct AIRequestExecutorTests {
    private static let hello = ScriptedAPI.Reply.http(body: ScriptedAPI.events([
        #"{"choices":[{"delta":{"content":"Hello"}}]}"#,
        #"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#,
    ]))
    private nonisolated static let quick = RetryPolicy(busy: [0, 0, 0], offline: [0, 0], incomplete: [0, 0])

    private func makeRequest(
        endpoint: String = "https://api.example.com/v1",
        strategy: any APIFormatStrategy = OpenAIFormatStrategy(),
        history: [Message] = [Message(role: .user, content: "hi")]
    ) -> AIRequest {
        let config = AIRequestConfig(format: .openAI, endpoint: endpoint, apiKey: "test", modelName: "test-model", strategy: strategy)
        return AIRequest(config: config, options: MessageBuilderOptions(config: config)) { MessageBuilder.build(from: history, options: $0) }
    }

    /// 发送请求并收集全部内容。
    private func run(
        _ replies: [ScriptedAPI.Reply],
        policy: RetryPolicy = quick,
        request: AIRequest? = nil
    ) async -> (deltas: [String], error: (any Error)?, requests: [[String: Any]]) {
        let api = ScriptedAPI(replies)
        let executor = AIRequestExecutor(session: api.session, retryPolicy: policy)
        let request = request ?? makeRequest()
        let (stream, continuation) = AsyncStream<StreamingDelta>.makeStream()
        await executor.stream(request, toolDefinitions: [], to: continuation)
        continuation.finish()

        var deltas: [String] = []
        var failure: (any Error)?
        for await delta in stream {
            switch delta {
            case .content(let text): deltas.append(text)
            case .reasoning(let text): deltas.append("reasoning:" + text)
            case .toolCall(let call): deltas.append("call:" + call.toolName + (call.isTruncated ? ":truncated" : ""))
            case .retrying: deltas.append("retrying")
            case .done: deltas.append("done")
            case .usage: break
            case .error(let error): failure = error
            }
        }
        return (deltas, failure, api.requests)
    }

    // MARK: - 历史里的调用 ID

    @Test("只有 Chat Completions 原样发回以前轮次的调用 ID", arguments: APIFormat.allCases)
    func callIDsFromEarlierTurns(format: APIFormat) async throws {
        // 直接连 Mistral 时，别的写法会让整个请求被拒绝
        var step = TestFixtures.makeToolCall(id: "a1B2c3D4e", toolName: "read_file", arguments: ["path": "/a"])
        step.responseID = "1"
        let history = [
            Message(role: .user, content: "go"),
            Message(role: .command, content: "", toolCall: step, toolOutput: "ok"),
            Message(role: .assistant, content: "Done."),
            Message(role: .user, content: "next"),
        ]
        let config = AIRequestConfig(format: format, endpoint: "https://api.mistral.ai/v1", apiKey: "test", modelName: "m", strategy: OpenAIFormatStrategy())
        let request = AIRequest(config: config, options: MessageBuilderOptions(config: config)) { MessageBuilder.build(from: history, options: $0) }
        let sent = try #require(await run([Self.hello], request: request).requests.first?["messages"] as? [[String: Any]])
        let callID = try #require((sent[1]["tool_calls"] as? [[String: Any]])?.first?["id"] as? String)
        #expect(sent[2]["tool_call_id"] as? String == callID)
        #expect((callID == "a1B2c3D4e") == (format == .openAI))
    }

    // MARK: - Gemini 兼容接口的签名

    /// 一次回复里的两个调用，只有第一个带签名，和 Gemini 返回的一样。
    private func signedStep(signature: String?) -> [Message] {
        ["a", "b"].map { id in
            var call = TestFixtures.makeToolCall(id: id, toolName: "read_file", arguments: ["path": "/" + id])
            call.responseID = "1"
            if id == "a", let signature {
                call.replay = ProviderReplay(source: makeRequest().config.replaySource, items: [
                    ["id": "a", "extra_content": ["google": ["thought_signature": signature]]],
                ])
            }
            return Message(role: .command, content: "", toolCall: call, toolOutput: "ok")
        }
    }

    /// 请求里每个工具调用带的签名，没有的是 nil。
    private func signatures(in request: [String: Any]) throws -> [String?] {
        let messages = try #require(request["messages"] as? [[String: Any]])
        #expect(!messages.contains { $0.keys.contains { $0.hasPrefix("_") } })
        return messages.flatMap { $0["tool_calls"] as? [[String: Any]] ?? [] }.map {
            (($0["extra_content"] as? [String: Any])?["google"] as? [String: String])?["thought_signature"]
        }
    }

    @Test("签名原样带回；轮次结束或换了模型就不再发")
    func returnsSignatures() async throws {
        let open = [Message(role: .user, content: "go")] + signedStep(signature: "s1")
        #expect(try signatures(in: await run([Self.hello], request: makeRequest(history: open)).requests[0]) == ["s1", nil])

        let finished = open + [Message(role: .assistant, content: "Done."), Message(role: .user, content: "next")]
        #expect(try signatures(in: await run([Self.hello], request: makeRequest(history: finished)).requests[0]) == [nil, nil])

        let elsewhere = makeRequest(endpoint: "https://other.example.com/v1", history: open)
        #expect(try signatures(in: await run([Self.hello], request: elsewhere).requests[0]) == [nil, nil])
    }

    @Test("签名丢了或失效时，被拒绝后换成占位值再发", arguments: [nil, "stale"])
    func replacesSignatures(signature: String?) async throws {
        let refused = ScriptedAPI.Reply.http(status: 400, body: signature == nil
            ? #"[{"error":{"code":400,"message":"Function call is missing a thought_signature in functionCall parts."}}]"#
            : #"[{"error":{"code":400,"message":"Thought signature is not valid."}}]"#)
        let request = makeRequest(history: [Message(role: .user, content: "go")] + signedStep(signature: signature))
        let refusals = signature == nil ? 1 : 2
        let result = await run(Array(repeating: refused, count: refusals) + [Self.hello], request: request)

        #expect(result.deltas == ["Hello", "done"])
        #expect(result.requests.count == refusals + 1)
        #expect(try signatures(in: result.requests[0]) == [signature, nil])
        #expect(try signatures(in: try #require(result.requests.last)) == [GeminiFormatStrategy.placeholderSignature, nil])
    }

    // MARK: - 重试

    @Test("服务商暂时处理不了时重试", arguments: [408, 429, 500, 502, 503, 529])
    func retriesWhenBusy(status: Int) async {
        let result = await run([.http(status: status, body: #"{"error":{"message":"try later"}}"#), Self.hello])
        #expect(result.deltas == ["retrying", "Hello", "done"])
        #expect(result.error == nil)
        #expect(result.requests.count == 2)
    }

    @Test("一直不恢复时把最后一次的错误告诉用户")
    func givesUpEventually() async {
        let busy = ScriptedAPI.Reply.http(status: 503, body: #"{"error":{"message":"overloaded"}}"#)
        let result = await run(Array(repeating: busy, count: 10))
        #expect(result.requests.count == 4)
        #expect(result.deltas == ["retrying", "retrying", "retrying"])
        guard case AIServiceError.apiError(503, "overloaded")? = result.error else {
            Issue.record("Unexpected error: \(String(describing: result.error))")
            return
        }
    }

    @Test("重试也没用的错误立即返回", arguments: [
        (401, [:], #"{"error":{"message":"invalid key"}}"#),
        (404, [:], #"{"error":{"message":"no such model"}}"#),
        (429, [:], #"{"error":{"code":"insufficient_quota","message":"You exceeded your current quota"}}"#),
        (500, ["x-should-retry": "false"], #"{"error":{"message":"broken"}}"#),
        (429, ["Retry-After": "3600"], #"{"error":{"message":"come back in an hour"}}"#),
    ] as [(Int, [String: String], String)])
    func permanentErrors(status: Int, headers: [String: String], body: String) async {
        let result = await run([.http(status: status, headers: headers, body: body), Self.hello])
        #expect(result.deltas.isEmpty)
        #expect(result.requests.count == 1)
        guard case AIServiceError.apiError(status, _)? = result.error else {
            Issue.record("Unexpected error: \(String(describing: result.error))")
            return
        }
    }

    @Test("按服务商要求的时间等待", arguments: [
        (["Retry-After": "0.3"], "{}"),
        (["Retry-After-Ms": "300"], "{}"),
        ([:], #"{"error":{"details":[{"retryDelay": "0.3s"}]}}"#),
    ] as [([String: String], String)])
    func honoursRequestedDelay(headers: [String: String], body: String) async {
        let start = ContinuousClock.now
        let result = await run([.http(status: 429, headers: headers, body: body), Self.hello])
        #expect(result.deltas == ["retrying", "Hello", "done"])
        #expect(start.duration(to: .now) >= .milliseconds(300))
    }

    @Test("还没得到回应就断网时重试")
    func retriesWhenOffline() async {
        let result = await run([.failure(.notConnectedToInternet), .failure(.networkConnectionLost), Self.hello])
        #expect(result.deltas == ["retrying", "retrying", "Hello", "done"])
    }

    @Test("回复到一半断开：重新请求，之前的部分作废")
    func retriesAfterCutOff() async {
        let half = ScriptedAPI.events([#"{"choices":[{"delta":{"content":"Hel"}}]}"#], done: false)
        let result = await run([.http(body: half, cutOff: .networkConnectionLost), Self.hello])
        #expect(result.deltas.suffix(3) == ["retrying", "Hello", "done"])
        #expect(result.error == nil)
    }

    @Test("流中途收到过载错误时重试")
    func retriesAfterStreamError() async {
        let overloaded = ScriptedAPI.events([#"{"error":{"type":"overloaded_error","message":"Overloaded"}}"#], done: false)
        let result = await run([.http(body: overloaded), Self.hello])
        #expect(result.deltas == ["retrying", "Hello", "done"])
    }

    @Test("什么都没回复时重新请求")
    func retriesEmptyReply() async {
        let empty = ScriptedAPI.Reply.http(body: ScriptedAPI.events([#"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#]))
        let result = await run([empty, Self.hello])
        #expect(result.deltas == ["retrying", "Hello", "done"])
        // 一直是空的也要正常结束，由上层给出说明
        let allEmpty = await run([empty, empty, empty])
        #expect(allEmpty.deltas == ["retrying", "retrying", "done"])
        #expect(allEmpty.error == nil)
    }

    @Test("服务商写到一半自己停下：重试", arguments: ["insufficient_system_resource", "network_error"])
    func retriesInterruptedReply(reason: String) async throws {
        let result = await run([.http(body: ScriptedAPI.events([
            #"{"choices":[{"delta":{"content":"Hel"}}]}"#,
            #"{"choices":[{"delta":{},"finish_reason":"\#(reason)"}]}"#,
        ])), Self.hello])
        #expect(result.deltas == ["Hel", "retrying", "Hello", "done"])

        let api = ScriptedAPI([
            .http(body: #"{"choices":[{"finish_reason":"\#(reason)","message":{"content":"half"}}]}"#),
            .http(body: #"{"choices":[{"finish_reason":"stop","message":{"content":"whole"}}]}"#),
        ])
        var executor = AIRequestExecutor(session: api.session)
        executor.backgroundPolicy = Self.quick
        #expect(try await executor.complete(makeRequest(), maxTokens: 10) == "whole")
    }

    @Test("工具调用没有传完就结束：重试，最后一次按截断交出，不会执行")
    func incompleteToolCall() async {
        let half = ScriptedAPI.Reply.http(body: ScriptedAPI.events([
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"write_file","arguments":"{\"path\":"}}]}}]}"#,
        ], done: false))
        let result = await run([half, half, half])
        #expect(result.requests.count == 3)
        #expect(result.deltas == ["retrying", "retrying", "call:write_file:truncated", "done"])
    }

    @Test("等待重试时可以取消")
    func cancellation() async {
        let api = ScriptedAPI([.http(status: 503, body: "{}")])
        let executor = AIRequestExecutor(session: api.session, retryPolicy: RetryPolicy(busy: [30]))
        let request = makeRequest()
        let start = ContinuousClock.now
        let task = Task {
            let (_, continuation) = AsyncStream<StreamingDelta>.makeStream()
            await executor.stream(request, toolDefinitions: [], to: continuation)
        }
        while api.requests.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        await task.value
        #expect(start.duration(to: .now) < .seconds(5))
        #expect(api.requests.count == 1)
    }

    // MARK: - 写法修正

    private var toolHistory: [Message] {
        [
            Message(role: .user, content: "go"),
            Message(role: .command, content: "", toolCall: TestFixtures.makeToolCall(), toolOutput: "ok", reasoningContent: "because"),
        ]
    }

    @Test("端点要求带上推理内容时补上再发，不算重试")
    func addsReasoning() async throws {
        let rejected = ScriptedAPI.Reply.http(status: 400, body: #"{"error":{"message":"The `reasoning_content` in the thinking mode must be passed back to the API."}}"#)
        let result = await run([rejected, Self.hello], request: makeRequest(history: toolHistory))
        #expect(result.deltas == ["Hello", "done"])
        let sent = try result.requests.map { try #require($0["messages"] as? [[String: Any]])[1] }
        #expect(sent[0]["reasoning_content"] == nil)
        #expect(sent[1]["reasoning_content"] as? String == "because")
    }

    @Test("端点不接受推理内容时去掉再发；还是不行就不再试")
    func removesReasoning() async throws {
        let rejected = ScriptedAPI.Reply.http(status: 400, body: #"{"error":{"message":"reasoning_content is not allowed"}}"#)
        let request = makeRequest(endpoint: "https://api.deepseek.com", history: toolHistory)
        let result = await run([rejected, rejected, Self.hello], request: request)
        #expect(result.requests.count == 2)
        #expect(result.error != nil)
        let sent = try result.requests.map { try #require($0["messages"] as? [[String: Any]])[1] }
        #expect(sent[0]["reasoning_content"] as? String == "because")
        #expect(sent[1]["reasoning_content"] == nil)
    }

    @Test("内容超长不算写法问题，直接交给上层腾出空间")
    func contextOverflow() async throws {
        let body = #"{"error":{"message":"This model's maximum context length is 128000 tokens. However, your messages resulted in 130000 tokens. Please reduce the length of the messages or max_tokens."}}"#
        let result = await run([.http(status: 400, body: body), Self.hello])
        #expect(result.requests.count == 1)
        #expect((result.error as? AIServiceError)?.isContextOverflow == true)
    }

    @Test("后台请求：被拒绝的参数逐个去掉")
    func completeDropsRejectedParameters() async throws {
        let api = ScriptedAPI([
            .http(status: 400, body: #"{"error":{"message":"Unsupported parameter: 'max_tokens' is not supported with this model. Use 'max_completion_tokens' instead."}}"#),
            .http(status: 422, body: #"{"error":{"message":"Unsupported value: 'temperature' does not support 0.3 with this model."}}"#),
            .http(status: 400, body: #"{"error":{"message":"Unsupported value: 'reasoning_effort' does not support 'none' with this model."}}"#),
            .http(body: #"{"choices":[{"message":{"content":" summary "}}]}"#),
        ])
        let text = try await AIRequestExecutor(session: api.session).complete(makeRequest(), maxTokens: 500)
        #expect(text == "summary")
        let last = try #require(api.requests.last)
        #expect(last["max_tokens"] == nil && last["temperature"] == nil && last["reasoning_effort"] == nil)
        #expect(last["max_completion_tokens"] as? Int == 500)
    }

    @Test("后台请求：模型不能关掉推理时，不带这个设置再发")
    func completeWithMandatoryReasoning() async throws {
        let api = ScriptedAPI([
            .http(status: 400, body: #"{"error":{"message":"Reasoning is mandatory for this endpoint and cannot be disabled."}}"#),
            .http(body: #"{"choices":[{"message":{"content":"summary"}}]}"#),
        ])
        #expect(try await AIRequestExecutor(session: api.session).complete(makeRequest(), maxTokens: 500) == "summary")
        #expect(api.requests.map { $0["reasoning_effort"] as? String } == ["none", nil])
    }

    @Test("后台请求：出错时抛出服务商的说明")
    func completeThrows() async {
        let api = ScriptedAPI([.http(status: 401, body: #"{"error":{"message":"invalid key"}}"#)])
        await #expect(throws: AIServiceError.self) {
            try await AIRequestExecutor(session: api.session).complete(makeRequest(), maxTokens: 10)
        }
        #expect(api.requests.count == 1)
    }

    @Test("后台请求：没写完或者被拦下的回复不当成结果，也不重发", arguments: [
        (APIFormat.openAI, #"{"choices":[{"finish_reason":"length","message":{"content":"half"}}]}"#),
        (.openAI, #"{"choices":[{"finish_reason":"model_length","message":{"content":"half"}}]}"#),
        (.openAI, #"{"choices":[{"finish_reason":"content_filter","message":{"content":"half"}}]}"#),
        (.openAI, #"{"choices":[{"finish_reason":"sensitive","message":{"content":"half"}}]}"#),
        (.openAI, #"{"choices":[{"finish_reason":"stop","message":{"content":[{"type":"thinking","thinking":[{"type":"text","text":"hm"}]}]}}]}"#),
        (.openAIResponses, #"{"status":"incomplete","output":[{"type":"message","content":[{"type":"output_text","text":"half"}]}]}"#),
        (.openAIResponses, #"{"status":"completed","output":[{"type":"message","content":[{"type":"refusal","refusal":"I can't help."}]}]}"#),
        (.anthropic, #"{"stop_reason":"max_tokens","content":[{"type":"text","text":"half"}]}"#),
        (.anthropic, #"{"stop_reason":"refusal","content":[{"type":"text","text":"half"}]}"#),
        (.gemini, #"{"candidates":[{"finishReason":"MAX_TOKENS","content":{"parts":[{"text":"half"}]}}]}"#),
        (.gemini, #"{"candidates":[{"finishReason":"SAFETY","content":{"parts":[{"text":"half"}]}}]}"#),
    ])
    func completeRejectsUnfinishedReplies(format: APIFormat, body: String) async {
        let api = ScriptedAPI([.http(body: body), .http(body: body)])
        await #expect(throws: AIServiceError.self) {
            try await AIRequestExecutor(session: api.session).complete(makeRequest(strategy: strategy(for: format)), maxTokens: 10)
        }
        #expect(api.requests.count == 1)
    }

    @Test("后台请求：正常结束的回复照常使用", arguments: [
        (APIFormat.openAI, #"{"choices":[{"finish_reason":"stop","message":{"content":"done"}}]}"#),
        (.openAI, #"{"choices":[{"finish_reason":"stop","message":{"content":[{"type":"thinking","thinking":[{"type":"text","text":"hm"}]},{"type":"text","text":"done"}]}}]}"#),
        (.openAIResponses, #"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"done"}]}]}"#),
        (.anthropic, #"{"stop_reason":"end_turn","content":[{"type":"text","text":"done"}]}"#),
        (.gemini, #"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"done"}]}}]}"#),
    ])
    func completeAcceptsFinishedReplies(format: APIFormat, body: String) async throws {
        let api = ScriptedAPI([.http(body: body)])
        #expect(try await AIRequestExecutor(session: api.session).complete(makeRequest(strategy: strategy(for: format)), maxTokens: 10) == "done")
    }

    private func strategy(for format: APIFormat) -> any APIFormatStrategy {
        switch format {
        case .openAI: OpenAIFormatStrategy()
        case .openAIResponses: OpenAIResponsesFormatStrategy()
        case .anthropic: AnthropicFormatStrategy()
        case .gemini: GeminiFormatStrategy()
        }
    }

    @Test("写在正文开头的思考要去掉；正文里提到的标记保留", arguments: [
        ("<think>hm {\"save\": []}</think>\n\nanswer", "answer"), ("hm</think>answer", "answer"),
        ("hm\n</think>\n\nanswer", "answer"), ("</think>answer", "answer"), ("answer", "answer"),
        ("Use the <think>…</think> tags", "Use the <think>…</think> tags"),
        ("The parser stops at </think> on web1", "The parser stops at </think> on web1"),
        ("The tag `</think>` ends it", "The tag `</think>` ends it"), ("结束标记（</think>）", "结束标记（</think>）"),
    ])
    func dropsInlineThinking(content: String, expected: String) throws {
        let body = try JSONSerialization.data(withJSONObject: ["choices": [["finish_reason": "stop", "message": ["content": content]]]])
        #expect(try OpenAIFormatStrategy().parseNonStreamingContent(from: body) == expected)
    }

    @Test("从错误说明判断推理内容该补上还是去掉", arguments: [
        ("Missing reasoning_content in messages", ReasoningHint.add),
        ("Missing thinking block", .add),
        ("The `reasoning_content` in the thinking mode must be passed back to the API.", .add),
        ("reasoning_content is not allowed for this model", .remove),
        ("thinking field is invalid", .remove),
        ("messages.1.content.0: The block is bound to a different conversation", .remove),
        ("The encrypted content could not be verified", .remove),
        ("Item 'fc_1' of type 'function_call' was provided without its required 'reasoning' item", .remove),
        ("Function call is missing a thought_signature", .remove),
        ("rate limit exceeded", nil),
        ("temperature is not allowed", nil),
    ])
    func reasoningHint(message: String, expected: ReasoningHint?) {
        #expect(ReasoningHint(errorMessage: message) == expected)
    }
}

// MARK: - 流式事件

@Suite("ServerSentEventParser")
struct ServerSentEventParserTests {
    private func parse(_ text: String) -> [ServerSentEvent] {
        var parser = ServerSentEventParser()
        var events = text.utf8.compactMap { parser.consume($0) }
        if let last = parser.finish() { events.append(last) }
        return events
    }

    @Test("事件名、CRLF、注释、冒号后没有空格、末尾没有换行")
    func formats() {
        let events = parse(": keep-alive\r\nevent: a\r\ndata: {\"n\":1}\r\n\r\ndata:{\"n\":2}\n\ndata: [DONE]\n\ndata: {\"n\":3}")
        #expect(events.map(\.name) == ["a", nil, ServerSentEvent.doneMarker, nil])
        #expect(events.map { $0.json["n"] as? Int } == [1, 2, nil, 3])
    }

    @Test("字符串里的 Unicode 换行符不会把事件切断")
    func unicodeLineSeparators() {
        let text = "a\u{2028}b\u{0085}c\u{2029}d"
        #expect(parse("data: {\"t\":\"\(text)\"}\n\n").first?.json["t"] as? String == text)
    }

    @Test("一条事件分成多个 data 行")
    func multilineData() {
        #expect(parse("data: {\"a\":\ndata: 1}\n\n").first?.json["a"] as? Int == 1)
        // 坏掉的一条不影响后面的
        #expect(parse("data: {broken\n\ndata: {\"a\":2}\n\n").compactMap { $0.json["a"] as? Int } == [2])
    }

    @Test("不是事件流，而是一行 JSON")
    func plainJSON() {
        #expect(parse(#"{"error":{"message":"bad"}}"#).first?.json["error"] != nil)
    }
}

// MARK: - Chat Completions 解析

@Suite("OpenAIStreamParser")
struct OpenAIStreamParserTests {
    private static let source = ProviderReplay.Source(format: "openai", endpoint: "https://api.example.com/v1", model: "test-model")

    private func parse(_ chunks: [String]) throws -> (deltas: [StreamingDelta], isComplete: Bool) {
        var parser = OpenAIStreamParser(source: Self.source)
        var deltas: [StreamingDelta] = []
        for chunk in chunks {
            let json = try #require(JSONSerialization.jsonObject(with: Data(chunk.utf8)) as? [String: Any])
            deltas += parser.handle(event: nil, json: json)
        }
        let isComplete = parser.isComplete
        return (deltas + parser.finish(), isComplete)
    }

    private func calls(_ deltas: [StreamingDelta]) -> [ToolCall] {
        deltas.compactMap { if case .toolCall(let call) = $0 { call } else { nil } }
    }

    @Test("参数分段到达；说明从参数里取")
    func accumulatesArguments() throws {
        let result = try parse([
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"read_file","arguments":""}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"path\":\"/a\","}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"explanation\":\"look\"}"}}]}}]}"#,
            #"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
        ])
        let call = try #require(calls(result.deltas).first)
        #expect(call.id == "a")
        #expect(call.explanation == "look")
        #expect(try call.decodedArguments()["path"] as? String == "/a")
        #expect(result.isComplete)
    }

    @Test("几个调用都标成 index 0 时按 id 区分；没有 id 时自己生成")
    func brokenIndexesAndIDs() throws {
        let collided = try parse([
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"one","arguments":"{}"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"b","function":{"name":"two","arguments":"{}"}}]}}]}"#,
        ])
        #expect(calls(collided.deltas).map(\.toolName) == ["one", "two"])
        #expect(calls(collided.deltas).map(\.id) == ["a", "b"])

        let anonymous = try parse([
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"one","arguments":"{}"}},{"index":1,"function":{"name":"two","arguments":"{}"}}]}}]}"#,
        ])
        let ids = calls(anonymous.deltas).map(\.id)
        #expect(ids.count == 2 && Set(ids).count == 2 && ids.allSatisfy { !$0.isEmpty })
    }

    @Test("Gemini 的签名和调用一起留下来，不管在哪一段里到达")
    func keepsSignatures() throws {
        let result = calls(try parse([
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"one","arguments":""},"extra_content":{"google":{"thought_signature":"s1"}}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{}"}},{"index":1,"id":"b","function":{"name":"two","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}"#,
        ]).deltas)
        let replay = try #require(result.first?.replay)
        #expect(replay.source == Self.source)
        #expect(replay.items.map { $0["id"] as? String } == ["a"])
        #expect(((replay.items[0]["extra_content"] as? [String: Any])?["google"] as? [String: String])?["thought_signature"] == "s1")
        #expect(result.last?.replay == nil)

        let plain = calls(try parse([
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"one","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}"#,
        ]).deltas)
        #expect(plain.count == 1 && plain[0].replay == nil)
    }

    @Test("内容分成思考和正文几段时都能取出")
    func contentInParts() throws {
        let deltas = try parse([
            #"{"choices":[{"delta":{"content":[{"type":"thinking","thinking":[{"type":"text","text":"hm"}]}]}}]}"#,
            #"{"choices":[{"delta":{"content":[{"type":"thinking","thinking":[{"type":"text","text":"!"}]},{"type":"text","text":"The"}]}}]}"#,
            #"{"choices":[{"delta":{"content":" answer"},"finish_reason":"stop"}]}"#,
        ]).deltas
        #expect(deltas.compactMap { if case .reasoning(let text) = $0 { text } else { nil } } == ["hm", "!"])
        #expect(deltas.compactMap { if case .content(let text) = $0 { text } else { nil } } == ["The", " answer"])
    }

    @Test("推理字段两种名字都认；安全策略拦下时给出说明；错误事件")
    func otherFields() throws {
        let reasoning = try parse([#"{"choices":[{"delta":{"reasoning":"hm"}}]}"#])
        guard case .reasoning("hm")? = reasoning.deltas.first else { Issue.record("No reasoning"); return }

        let filtered = try parse([#"{"choices":[{"delta":{},"finish_reason":"content_filter"}]}"#])
        guard case .content(OpenAIStreamParser.refusalNotice)? = filtered.deltas.first else { Issue.record("No notice"); return }

        let failed = try parse([#"{"error":{"message":"boom","code":502}}"#])
        guard case .error(AIServiceError.apiError(502, "boom"))? = failed.deltas.first else { Issue.record("No error"); return }
    }

    @Test("端点忽略 stream 参数、一次返回完整回复")
    func nonStreamingReply() throws {
        let result = try parse([
            #"{"choices":[{"message":{"content":"Hi","tool_calls":[{"id":"a","function":{"name":"one","arguments":"{}"}},{"id":"b","function":{"name":"two","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}"#,
        ])
        guard case .content("Hi")? = result.deltas.first else { Issue.record("No text"); return }
        #expect(calls(result.deltas).map(\.toolName) == ["one", "two"])
    }

    @Test("没有 finish_reason 时：有正文、参数完整都算完整，参数不完整或什么都没有不算")
    func completeness() throws {
        #expect(try parse([#"{"choices":[{"delta":{"content":"a"}}]}"#]).isComplete)
        #expect(try parse([#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"n","arguments":"{}"}}]}}]}"#]).isComplete)
        #expect(try !parse([#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"n","arguments":"{\"a"}}]}}]}"#]).isComplete)
        #expect(try !parse([]).isComplete)
    }
}

// MARK: - 错误与地址

@Suite("AIServiceError parsing")
struct AIServiceErrorParsingTests {
    @Test("各家的错误格式都能取出说明", arguments: [
        (#"{"error":{"message":"bad"}}"#, "bad"),
        (#"{"error":"bad"}"#, "bad"),
        (#"[{"error":{"message":"bad","status":"INVALID_ARGUMENT"}}]"#, "bad"),
        (#"{"message":"bad"}"#, "bad"),
        (#"{"detail":"bad"}"#, "bad"),
        ("bad", "bad"),
        (#"{"error":{"message":"Provider returned error","metadata":{"raw":"{\"error\":{\"message\":\"bad\"}}"}}}"#, "Provider returned error: bad"),
        (#"{"error":{"message":"Provider returned error","metadata":{"raw":{"message":"bad"}}}}"#, "Provider returned error: bad"),
        (#"{"error":{"message":"Provider returned error","metadata":{"raw":"bad"}}}"#, "Provider returned error: bad"),
        (#"{"error":{"message":"bad","metadata":{"raw":null}}}"#, "bad"),
    ])
    func messages(body: String, expected: String) {
        guard case .apiError(400, expected) = AIServiceError(statusCode: 400, body: Data(body.utf8)) else {
            Issue.record("Wrong message for \(body)")
            return
        }
    }

    @Test("说明里没有写出参数名时补上")
    func parameterName() {
        func message(_ body: String) -> String? {
            guard case .apiError(_, let message) = AIServiceError(statusCode: 400, body: Data(body.utf8)) else { return nil }
            return message
        }
        #expect(message(#"{"error":{"message":"'none' is not supported","param":"reasoning.effort"}}"#) == "'none' is not supported [param: reasoning.effort]")
        #expect(message(#"{"error":{"message":"Unknown parameter: 'x'","param":"x"}}"#) == "Unknown parameter: 'x'")
        #expect(message(#"{"error":{"message":"Bad request","param":null}}"#) == "Bad request")
    }

    @Test("网页和空正文不显示原文", arguments: ["<html><body>502 Bad Gateway</body></html>", ""])
    func htmlBody(body: String) {
        guard case .apiError(502, let message) = AIServiceError(statusCode: 502, body: Data(body.utf8)) else { return }
        #expect(!message.isEmpty && !message.contains("<"))
    }

    @Test("识别内容超长", arguments: [
        "prompt is too long: 210000 tokens > 200000 maximum",
        "This model's maximum context length is 65536 tokens.",
        "Your input exceeds the context window of this model.",
        "The input token count (1200000) exceeds the maximum number of tokens allowed (1048576).",
        "Please reduce the length of the messages or completion",
        "Range of input length should be [1, 98304]",
    ])
    func overflow(message: String) {
        #expect(AIServiceError.apiError(statusCode: 400, message: message).isContextOverflow)
    }

    @Test("限流和其他错误不当成内容超长", arguments: [
        (429, "Rate limit reached: too many tokens per minute, please wait"),
        (400, "Rate limit reached for context length tier"),
        (400, "Invalid value for max_tokens"),
        (401, "invalid key"),
    ])
    func notOverflow(status: Int, message: String) {
        #expect(!AIServiceError.apiError(statusCode: status, message: message).isContextOverflow)
        #expect(AIServiceError.apiError(statusCode: 413, message: message).isContextOverflow)
    }
}

@Suite("AI endpoint URLs")
struct AIEndpointURLTests {
    @Test("Chat Completions：补全接口路径", arguments: [
        ("https://api.example.com/v1", "https://api.example.com/v1/chat/completions"),
        ("https://api.example.com/v1/", "https://api.example.com/v1/chat/completions"),
        ("  api.example.com/v1 ", "https://api.example.com/v1/chat/completions"),
        ("http://192.168.1.2:11434/v1", "http://192.168.1.2:11434/v1/chat/completions"),
        ("https://api.example.com/v1/chat/completions", "https://api.example.com/v1/chat/completions"),
        ("https://x.openai.azure.com/openai/deployments/m/chat/completions?api-version=1", "https://x.openai.azure.com/openai/deployments/m/chat/completions?api-version=1"),
        ("https://x.example.com/v1?key=1", "https://x.example.com/v1/chat/completions?key=1"),
        ("https://api.example.com/v1/messages", "https://api.example.com/v1/chat/completions"),
    ])
    func chatCompletions(endpoint: String, expected: String) {
        #expect(OpenAIFormatStrategy().requestURL(endpoint: endpoint, model: "m", streaming: true)?.absoluteString == expected)
    }

    @Test("Responses：补全接口路径", arguments: [
        ("https://api.openai.com/v1", "https://api.openai.com/v1/responses"),
        ("https://api.openai.com/v1/responses", "https://api.openai.com/v1/responses"),
        ("https://api.openai.com/v1/chat/completions", "https://api.openai.com/v1/responses"),
        ("https://api.deepseek.com", "https://api.deepseek.com/responses"),
    ])
    func responses(endpoint: String, expected: String) {
        #expect(OpenAIResponsesFormatStrategy().requestURL(endpoint: endpoint, model: "m", streaming: true)?.absoluteString == expected)
    }

    @Test("Anthropic：补全接口路径", arguments: [
        ("https://api.anthropic.com", "https://api.anthropic.com/v1/messages"),
        ("https://api.anthropic.com/v1", "https://api.anthropic.com/v1/messages"),
        ("https://api.anthropic.com/v1/messages", "https://api.anthropic.com/v1/messages"),
        ("https://relay.example.com/anthropic/", "https://relay.example.com/anthropic/v1/messages"),
        ("https://relay.example.com/v1/chat/completions", "https://relay.example.com/v1/messages"),
    ])
    func anthropic(endpoint: String, expected: String) {
        #expect(AnthropicFormatStrategy().requestURL(endpoint: endpoint, model: "m", streaming: true)?.absoluteString == expected)
    }

    @Test("Gemini：模型名写在地址里", arguments: [
        ("https://generativelanguage.googleapis.com", "https://generativelanguage.googleapis.com/v1beta/models/m:streamGenerateContent?alt=sse"),
        ("https://generativelanguage.googleapis.com/v1beta/", "https://generativelanguage.googleapis.com/v1beta/models/m:streamGenerateContent?alt=sse"),
        ("https://generativelanguage.googleapis.com/v1beta/openai/chat/completions", "https://generativelanguage.googleapis.com/v1beta/models/m:streamGenerateContent?alt=sse"),
        ("https://generativelanguage.googleapis.com/v1beta/models/old:streamGenerateContent?alt=sse", "https://generativelanguage.googleapis.com/v1beta/models/m:streamGenerateContent?alt=sse"),
        ("https://aiplatform.googleapis.com/v1/publishers/google", "https://aiplatform.googleapis.com/v1/publishers/google/models/m:streamGenerateContent?alt=sse"),
        ("https://relay.example.com/v1/chat/completions", "https://relay.example.com/v1/models/m:streamGenerateContent?alt=sse"),
        ("https://relay.example.com/v1beta?team=1", "https://relay.example.com/v1beta/models/m:streamGenerateContent?team=1&alt=sse"),
    ])
    func gemini(endpoint: String, expected: String) {
        #expect(GeminiFormatStrategy().requestURL(endpoint: endpoint, model: "m", streaming: true)?.absoluteString == expected)
    }

    @Test("Gemini：非流式请求用另一个方法；模型名可以带前缀")
    func geminiNonStreaming() {
        let url = GeminiFormatStrategy().requestURL(endpoint: "https://generativelanguage.googleapis.com", model: "models/m", streaming: false)
        #expect(url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/m:generateContent")
    }
}
