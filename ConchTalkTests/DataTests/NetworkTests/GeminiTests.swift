/// 文件说明：GeminiTests，验证 Gemini 接口的请求格式、流式解析和多步工具调用。
import Foundation
import Testing
@testable import ConchTalk

private func object(_ json: String) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
}

private func text(_ value: Any) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
}

private let source = ProviderReplay.Source(format: "gemini", endpoint: "https://api.example.com/v1beta", model: "gemini-4-carbon")
private let placeholder = "skip_thought_signature_validator"

// MARK: - 请求

@Suite("Gemini request")
struct GeminiRequestTests {
    private static let tools: [[String: Any]] = [
        ["type": "function", "function": [
            "name": "read_file", "description": "Read a file",
            "parameters": ["type": "object", "properties": ["path": ["type": "string"]], "required": ["path"]] as [String: Any],
        ] as [String: Any]],
        ["type": "function", "function": [
            "name": "list_skills", "description": "List", "parameters": ["type": "object", "properties": [:] as [String: Any]] as [String: Any],
        ] as [String: Any]],
    ]

    private func body(
        _ messages: [[String: Any]] = [["role": "user", "content": "hi"]],
        model: String = "gemini-4-carbon", strategy: any APIFormatStrategy = GeminiFormatStrategy()
    ) throws -> [String: Any] {
        let data = try strategy.buildStreamingRequestBody(messages: messages, model: model, toolDefinitions: Self.tools)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// 历史里的一次工具调用。
    private func step(_ id: String, _ tool: String = "read_file", output: String, status: ToolOutcome.Status = .succeeded, replyID: String? = nil) -> Message {
        var call = ToolCall(id: id, name: tool, arguments: #"{"path":"/\#(id)"}"#).finished(ToolOutcome(status: status))
        call.responseID = replyID ?? id
        return Message(role: .command, content: "", toolCall: call, toolOutput: output)
    }

    @Test("系统提示单独发送；没有参数的工具不带参数表；请模型给出思考摘要")
    func basics() throws {
        let body = try body([["role": "system", "content": "rules"], ["role": "user", "content": "hi"]])
        #expect(try text(body["systemInstruction"]!) == #"{"parts":[{"text":"rules"}]}"#)
        #expect(try text(body["contents"]!) == #"[{"parts":[{"text":"hi"}],"role":"user"}]"#)
        #expect(try text(body["tools"]!) == #"[{"functionDeclarations":[{"description":"Read a file","name":"read_file","parametersJsonSchema":{"properties":{"path":{"type":"string"}},"required":["path"],"type":"object"}},{"description":"List","name":"list_skills"}]}]"#)
        #expect(try text(body["generationConfig"]!) == #"{"thinkingConfig":{"includeThoughts":true}}"#)
        #expect(Set(body.keys) == ["systemInstruction", "contents", "tools", "generationConfig"])
    }

    @Test("别的模型留下的历史：同一次回复的调用放在一起，结果按顺序放在下一条里")
    func rebuildsHistory() throws {
        let history = [
            Message(role: .user, content: "read both"),
            Message(role: .assistant, content: "Reading."),
            step("a", output: "one", replyID: "r1"),
            step("b", output: "missing", status: .failed, replyID: "r1"),
            step("c", output: "three"),
            Message(role: .system, content: "Note"),
        ]
        let contents = try #require(try body(MessageBuilder.build(from: history))["contents"])
        #expect(try text(contents) == text(JSONSerialization.jsonObject(with: Data(#"""
        [
          {"role": "user", "parts": [{"text": "read both"}]},
          {"role": "model", "parts": [
            {"text": "Reading."},
            {"functionCall": {"id": "a", "name": "read_file", "args": {"path": "/a"}}, "thoughtSignature": "\#(placeholder)"},
            {"functionCall": {"id": "b", "name": "read_file", "args": {"path": "/b"}}}
          ]},
          {"role": "user", "parts": [
            {"functionResponse": {"id": "a", "name": "read_file", "response": {"output": "one"}}},
            {"functionResponse": {"id": "b", "name": "read_file", "response": {"error": "missing"}}}
          ]},
          {"role": "model", "parts": [{"functionCall": {"id": "c", "name": "read_file", "args": {"path": "/c"}}, "thoughtSignature": "\#(placeholder)"}]},
          {"role": "user", "parts": [{"functionResponse": {"id": "c", "name": "read_file", "response": {"output": "three"}}}]},
          {"role": "user", "parts": [{"text": "[System: Note]"}]}
        ]
        """#.utf8))))
    }

    @Test("Gemini 2.5 不使用调用 ID")
    func omitsCallIDsForOldModels() throws {
        let history = [Message(role: .user, content: "read"), step("a", output: "one")]
        let contents = try text(try body(MessageBuilder.build(from: history), model: "gemini-2.5-pro")["contents"]!)
        #expect(!contents.contains(#""id""#))
        #expect(contents.contains(#"{"functionResponse":{"name":"read_file","response":{"output":"one"}}}"#))
    }

    @Test("模型自己的输出原样带回；中转服务丢了签名时补上占位值")
    func replaysOriginalOutput() throws {
        func sent(_ items: [[String: Any]]) throws -> String {
            var reply = step("a", output: "one")
            reply.toolCall?.replay = ProviderReplay(source: source, items: items)
            var options = MessageBuilderOptions()
            options.replaySource = source
            let messages = MessageBuilder.build(from: [Message(role: .user, content: "read"), reply], options: options)
            let contents = try #require(try body(messages)["contents"] as? [[String: Any]])
            #expect(contents.count == 3)
            return try text(contents[1]["parts"]!)
        }
        let signed = #"[{"text":"Reading."},{"functionCall":{"args":{},"id":"a","name":"read_file"},"thoughtSignature":"c2ln"}]"#
        #expect(try sent(JSONSerialization.jsonObject(with: Data(signed.utf8)) as! [[String: Any]]) == signed)
        #expect(try sent([["functionCall": ["id": "a", "name": "read_file"]]]).contains(placeholder))
    }

    @Test("对话总是由用户开始")
    func startsWithUser() throws {
        let contents = try #require(try body([["role": "assistant", "content": "Hi."], ["role": "user", "content": "go"]])["contents"] as? [[String: Any]])
        #expect(contents.map { $0["role"] as? String } == ["user", "model", "user"])
    }

    // MARK: 思考

    @Test("思考力度按模型换成对应的写法", arguments: [
        ("gemini-4-neon", "high", #"{"includeThoughts":true,"thinkingLevel":"HIGH"}"#),
        ("gemini-helium", "low", #"{"includeThoughts":true,"thinkingLevel":"LOW"}"#),
        ("models/gemini-3.5-flash", "medium", #"{"includeThoughts":true,"thinkingLevel":"MEDIUM"}"#),
        ("gemini-flash-latest", "low", #"{"includeThoughts":true,"thinkingLevel":"LOW"}"#),
        ("gemini-2.5-pro", "low", #"{"includeThoughts":true,"thinkingBudget":1024}"#),
        ("gemini-2.5-flash", "high", #"{"includeThoughts":true,"thinkingBudget":24576}"#),
    ])
    func thinkingEffort(model: String, effort: String, expected: String) throws {
        let config = try #require(try body(model: model, strategy: GeminiFormatStrategy(thinkingEffort: effort))["generationConfig"] as? [String: Any])
        #expect(try text(config["thinkingConfig"]!) == expected)
    }

    @Test("不会思考的模型不发送思考设置")
    func noThinking() throws {
        #expect(try body(model: "gemini-2.0-flash", strategy: GeminiFormatStrategy(thinkingEffort: "high"))["generationConfig"] == nil)
    }

    @Test("思考设置被拒绝：先不指定力度，再不行就完全不发", arguments: [
        "Thinking level MEDIUM is not supported for this model.", "Thinking is not enabled for models/gemma-3-27b-it",
        "Invalid value at 'generation_config.thinking_config.thinking_level'", "This model does not support thinking.",
    ])
    func thinkingFallback(message: String) throws {
        let error = AIServiceError.apiError(statusCode: 400, message: message)
        let unset = try #require(GeminiFormatStrategy(thinkingEffort: "medium").adjusted(after: error))
        #expect(try text(body(strategy: unset)["generationConfig"]!) == #"{"thinkingConfig":{"includeThoughts":true}}"#)
        let none = try #require(unset.adjusted(after: error))
        #expect(try body(strategy: none)["generationConfig"] == nil)
        #expect(none.adjusted(after: error) == nil)
    }

    @Test("与思考设置无关的错误不处理", arguments: [
        "API key not valid. Please pass a valid API key.", "models/x is not found for API version v1beta",
        "Function call is missing a thought_signature in functionCall parts.",
    ])
    func unrelatedErrors(message: String) {
        #expect(GeminiFormatStrategy(thinkingEffort: "low").adjusted(after: .apiError(statusCode: 400, message: message)) == nil)
    }

    // MARK: 后台请求

    @Test("后台请求：给思考留出余量，用最低力度，不发送 temperature", arguments: [
        ("gemini-4-carbon", #"{"maxOutputTokens":9000,"thinkingConfig":{"thinkingLevel":"LOW"}}"#),
        ("gemini-2.5-flash", #"{"maxOutputTokens":9000,"thinkingConfig":{"thinkingBudget":1024}}"#),
        ("gemini-2.0-flash", #"{"maxOutputTokens":9000}"#),
    ])
    func nonStreaming(model: String, expected: String) throws {
        let data = try GeminiFormatStrategy(thinkingEffort: "high").buildNonStreamingRequestBody(
            messages: [["role": "user", "content": "sum up"]], model: model, maxTokens: 1_000, temperature: 0.3, reasoningEffort: "none"
        )
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(try text(body["generationConfig"]!) == expected)
        #expect(Set(body.keys) == ["contents", "generationConfig"])
    }

    @Test("非流式回复不含思考；没有文字时报错")
    func nonStreamingReply() throws {
        let strategy = GeminiFormatStrategy()
        let reply = #"{"candidates":[{"content":{"parts":[{"text":"hm","thought":true},{"text":" Do"},{"text":"ne. "}]}}]}"#
        #expect(try strategy.parseNonStreamingContent(from: Data(reply.utf8)) == "Done.")
        #expect(throws: AIServiceError.self) { try strategy.parseNonStreamingContent(from: Data(#"{"promptFeedback":{"blockReason":"SAFETY"}}"#.utf8)) }
    }
}

// MARK: - 流式回复

@Suite("GeminiStreamParser")
struct GeminiStreamParserTests {
    private func parse(_ events: [String]) throws -> (deltas: [StreamingDelta], isComplete: Bool) {
        var parser = GeminiStreamParser(source: source)
        var deltas: [StreamingDelta] = []
        for event in events { deltas += try parser.handle(event: nil, json: object(event)) }
        let isComplete = parser.isComplete
        return (deltas + parser.finish(), isComplete)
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

    private static func event(_ parts: String, finish: String? = nil) -> String {
        let reason = finish.map { #","finishReason":"\#($0)""# } ?? ""
        return #"{"candidates":[{"content":{"role":"model","parts":[\#(parts)]}\#(reason)}]}"#
    }

    private static let call = #"{"functionCall":{"name":"read_file","args":{"path":"/a","explanation":"look"},"id":"call_1"},"thoughtSignature":"c2ln"}"#

    @Test("思考、说明和并行调用；原始输出附在第一个调用上，签名不变")
    func toolLoop() throws {
        let result = try parse([
            #"{"candidates":[{"content":{"role":"model","parts":[{"text":"Plan.","thought":true}]}}],"usageMetadata":{"trafficType":"ON_DEMAND"}}"#,
            Self.event(#"{"text":"Read"}"#),
            Self.event(#"{"text":"ing.","thoughtSignature":null}"#),
            Self.event(Self.call + #","# + #"{"functionCall":{"name":"list_directory","args":{},"id":"call_2"}}"#),
            #"{"candidates":[{"content":{"role":"model","parts":[{"text":""}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":39,"cachedContentTokenCount":30,"candidatesTokenCount":16,"thoughtsTokenCount":101,"totalTokenCount":156}}"#,
        ])
        #expect(result.isComplete)
        #expect(reasoning(result.deltas) == "Plan.")
        #expect(content(result.deltas) == "Reading.")
        let calls = calls(result.deltas)
        #expect(calls.map(\.id) == ["call_1", "call_2"])
        #expect(calls.map(\.toolName) == ["read_file", "list_directory"])
        #expect(calls[0].explanation == "look" && !calls[0].isTruncated)
        #expect(String(decoding: calls[1].argumentsJSON, as: UTF8.self) == "{}" && calls[1].replay == nil)
        let replay = try #require(calls[0].replay)
        #expect(replay.source == source)
        #expect(try text(replay.items) == #"[{"text":"Reading."},{"functionCall":{"args":{"explanation":"look","path":"/a"},"id":"call_1","name":"read_file"},"thoughtSignature":"c2ln"},{"functionCall":{"args":{},"id":"call_2","name":"list_directory"}}]"#)
        let usage = result.deltas.compactMap { if case .usage(let usage) = $0 { usage } else { nil } }
        #expect(usage == [StreamingTokenUsage(inputTokens: 39, outputTokens: 117, cacheReadInputTokens: 30)])
        guard case .done? = result.deltas.last else { Issue.record("Must end with done"); return }
    }

    @Test("带签名的内容不与别的合并，空文字上的签名也保留")
    func signedParts() throws {
        let result = try parse([
            Self.event(#"{"text":"A"},{"text":"B","thoughtSignature":"Yg=="},{"text":"C"},{"text":"D"},{"text":"","thoughtSignature":"ZA=="}"#),
            Self.event(Self.call, finish: "STOP"),
        ])
        #expect(content(result.deltas) == "ABCD")
        let items = try #require(calls(result.deltas).first?.replay?.items)
        #expect(items.map { $0["text"] as? String } == ["A", "B", "CD", "", nil])
        #expect(items.map { $0["thoughtSignature"] as? String } == [nil, "Yg==", nil, "ZA==", "c2ln"])
    }

    @Test("没有 ID 或 ID 重复时自己生成，带回的输出里不写")
    func callIDs() throws {
        let result = try parse([Self.event(#"{"functionCall":{"name":"a"}},{"functionCall":{"name":"b","id":"x"}},{"functionCall":{"name":"c","id":"x"}}"#, finish: "STOP")])
        let calls = calls(result.deltas)
        #expect(calls.count == 3 && Set(calls.map(\.id)).count == 3)
        #expect(calls.allSatisfy { $0.hasValidArgumentsJSON })
        let ids = calls.first?.replay?.items.map { ($0["functionCall"] as? [String: Any])?["id"] as? String }
        #expect(ids == [nil, "x", nil])
    }

    @Test("达到输出上限：文字后加说明；已经收到的调用是完整的", arguments: ["MAX_TOKENS", "CONTINUATION"])
    func outputLimit(reason: String) throws {
        let cutText = try parse([Self.event(#"{"text":"Half"}"#, finish: reason)])
        #expect(content(cutText.deltas) == "Half" + OpenAIFormatStrategy.truncationNotice(hadText: true))
        let cutAfterCall = try parse([Self.event(Self.call, finish: reason)])
        #expect(calls(cutAfterCall.deltas).map(\.isTruncated) == [false])
        #expect(content(cutAfterCall.deltas).isEmpty)
    }

    @Test("没有回答时说明原因")
    func stopped() throws {
        let filtered = try parse([#"{"candidates":[{"finishReason":"RECITATION"}]}"#])
        #expect(filtered.isComplete && content(filtered.deltas).contains("RECITATION"))
        let blocked = try parse([#"{"promptFeedback":{"blockReason":"PROHIBITED_CONTENT"},"usageMetadata":{"promptTokenCount":3}}"#])
        #expect(blocked.isComplete && content(blocked.deltas).contains("PROHIBITED_CONTENT"))
        let empty = try parse([Self.event(#"{"text":""}"#, finish: "STOP")])
        #expect(empty.isComplete && content(empty.deltas).isEmpty)
    }

    @Test("模型写坏了调用：算作没有完成；同时有完整的调用时照常执行")
    func brokenReply() throws {
        let broken = #"{"candidates":[{"content":{"parts":[{"text":"Let me"}]},"finishReason":"MALFORMED_FUNCTION_CALL","finishMessage":"call:read_file{"}]}"#
        let result = try parse([broken])
        #expect(!result.isComplete)
        guard case .error(AIServiceError.apiError(422, "MALFORMED_FUNCTION_CALL: call:read_file{"))? = result.deltas.last else {
            Issue.record("Unexpected: \(result.deltas)")
            return
        }
        let usable = try parse([Self.event(Self.call), broken])
        #expect(usable.isComplete && calls(usable.deltas).map(\.id) == ["call_1"])
    }

    @Test("中途断开：不算完整，收到的内容不原样带回")
    func cutOff() throws {
        let result = try parse([Self.event(#"{"text":"Reading."}"#), Self.event(Self.call)])
        #expect(!result.isComplete)
        let call = try #require(calls(result.deltas).first)
        #expect(!call.isTruncated && call.replay == nil)
    }

    @Test("错误事件", arguments: [
        (#"{"error":{"code":503,"message":"overloaded","status":"UNAVAILABLE"}}"#, 503, "overloaded"),
        (#"{"error":{"code":429,"message":"slow down","status":"RESOURCE_EXHAUSTED"}}"#, 429, "slow down"),
    ])
    func errors(event: String, status: Int, message: String) throws {
        let result = try parse([event, Self.event(#"{"text":"late"}"#)])
        guard case .error(AIServiceError.apiError(status, message))? = result.deltas.first, result.deltas.count == 1 else {
            Issue.record("Unexpected: \(result.deltas)")
            return
        }
    }
}

// MARK: - 一次完整的请求

@Suite("Gemini requests end to end")
struct GeminiExchangeTests {
    private static let callParts = #"[{"text":"Reading."},{"functionCall":{"args":{"path":"/a"},"id":"call_1","name":"read_file"},"thoughtSignature":"c2ln"}]"#
    private static let callReply = reply(callParts, finish: "STOP")
    private static let textReply = reply(#"[{"text":"Done."}]"#, finish: "STOP")

    private static func reply(_ parts: String, finish: String) -> ScriptedAPI.Reply {
        .http(body: ScriptedAPI.events([#"{"candidates":[{"content":{"role":"model","parts":\#(parts)},"finishReason":"\#(finish)"}]}"#], done: false))
    }

    private static func rejection(_ message: String) -> ScriptedAPI.Reply {
        .http(status: 400, body: #"{"error":{"code":400,"message":"\#(message)","status":"INVALID_ARGUMENT"}}"#)
    }

    private func send(_ history: [Message], with executor: AIRequestExecutor, effort: String? = nil) async -> [StreamingDelta] {
        let config = AIRequestConfig(
            format: .gemini, endpoint: source.endpoint, apiKey: "k", modelName: source.model, strategy: GeminiFormatStrategy(thinkingEffort: effort)
        )
        let request = AIRequest(config: config, options: MessageBuilderOptions(config: config)) { MessageBuilder.build(from: history, options: $0) }
        let (stream, continuation) = AsyncStream<StreamingDelta>.makeStream()
        await executor.stream(request, toolDefinitions: [], to: continuation)
        continuation.finish()
        return await stream.reduce(into: []) { $0.append($1) }
    }

    private func steps(after deltas: [StreamingDelta]) -> [Message] {
        let calls = deltas.compactMap { if case .toolCall(let call) = $0 { call } else { nil } }
        return [Message(role: .user, content: "read")] + calls.map { Message(role: .command, content: "", toolCall: $0, toolOutput: "data") }
    }

    /// 发出的请求里模型那一条的内容。
    private func modelParts(_ request: [String: Any]?) throws -> String {
        let contents = try #require(request?["contents"] as? [[String: Any]])
        return try text(try #require(contents.first { $0["role"] as? String == "model" }?["parts"]))
    }

    @Test("第二步带回上一步的原始输出和签名")
    func replaysOutput() async throws {
        let api = ScriptedAPI([Self.callReply, Self.textReply])
        let executor = AIRequestExecutor(session: api.session)
        let history = steps(after: await send([Message(role: .user, content: "read")], with: executor))
        _ = await send(history, with: executor)
        #expect(api.paths == Array(repeating: "/v1beta/models/gemini-4-carbon:streamGenerateContent", count: 2))
        #expect(try modelParts(api.requests.last) == Self.callParts)
    }

    @Test("签名失效时换成占位值再发")
    func dropsInvalidSignature() async throws {
        let api = ScriptedAPI([Self.callReply, Self.rejection("Thought signature is not valid."), Self.textReply])
        let executor = AIRequestExecutor(session: api.session)
        let history = steps(after: await send([Message(role: .user, content: "read")], with: executor))
        let deltas = await send(history, with: executor)
        guard case .content("Done.")? = deltas.first else { Issue.record("Unexpected: \(deltas)"); return }
        #expect(try modelParts(api.requests.last).contains(placeholder))
        #expect(try !modelParts(api.requests.last).contains("c2ln"))
    }

    @Test("模型写坏了调用：丢掉这次的内容，重新请求")
    func retriesBrokenReply() async throws {
        let api = ScriptedAPI([Self.reply(#"[{"text":"Let me"}]"#, finish: "MALFORMED_FUNCTION_CALL"), Self.callReply])
        let policy = RetryPolicy(incomplete: [0.01])
        let deltas = await send([Message(role: .user, content: "read")], with: AIRequestExecutor(session: api.session, retryPolicy: policy))
        #expect(api.requests.count == 2)
        #expect(deltas.contains { if case .retrying = $0 { true } else { false } })
        #expect(steps(after: deltas).count == 2)
    }

    @Test("模型不支持的思考力度只试一次")
    func remembersRejectedLevel() async throws {
        let api = ScriptedAPI([Self.rejection("Thinking level HIGH is not supported for this model."), Self.textReply, Self.textReply])
        let executor = AIRequestExecutor(session: api.session)
        for _ in 1...2 { _ = await send([Message(role: .user, content: "hi")], with: executor, effort: "high") }
        #expect(try api.requests.map { try text($0).contains("thinkingLevel") } == [true, false, false])
    }
}
