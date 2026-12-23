/// 文件说明：GeminiFormatStrategy，Gemini generateContent 接口的线上格式实现。
import Foundation

/// GeminiFormatStrategy：
/// 适用于 Gemini API，以及提供同样接口的 Vertex AI。
/// 与其他接口的主要区别：模型名写在地址里；工具结果由 `user` 一方发出；
/// 工具调用带有签名，在同一轮里必须原样带回，否则请求会被拒绝。
nonisolated struct GeminiFormatStrategy: APIFormatStrategy {
    /// 用户选择的思考力度；nil 不发送，由模型决定。
    let thinkingEffort: String?
    /// 思考设置被拒绝了几次：第一次之后不指定力度，第二次之后完全不发。
    private var thinkingRejections = 0

    init(thinkingEffort: String? = nil) {
        self.thinkingEffort = thinkingEffort
    }

    // MARK: - 请求

    /// 高力度的思考可能几分钟没有任何输出。
    var idleTimeout: TimeInterval { 300 }

    /// 用户填的可能只有域名，也可能是完整地址，还可能是切换格式之前留下的另一种接口的地址。
    func requestURL(endpoint: String, model: String, streaming: Bool) -> URL? {
        guard var components = Self.components(of: endpoint) else { return nil }
        var base = components.path
        let extra = #"/(models|openai|chat/completions|responses|messages)(/.*)?$"#
        if let range = base.range(of: extra, options: .regularExpression) { base.removeSubrange(range) }
        if base.isEmpty { base = "/v1beta" }
        let resource = model.contains("/") ? model : "models/" + model
        components.path = "\(base)/\(resource):\(streaming ? "streamGenerateContent" : "generateContent")"

        let query = (components.queryItems ?? []).filter { $0.name != "alt" } + (streaming ? [URLQueryItem(name: "alt", value: "sse")] : [])
        components.queryItems = query.isEmpty ? nil : query
        return components.url
    }

    func setAuthHeaders(on request: inout URLRequest, apiKey: String) {
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
    }

    func buildStreamingRequestBody(
        messages: [[String: Any]],
        model: String,
        toolDefinitions: [[String: Any]]
    ) throws -> Data {
        var body = body(messages: messages, model: model)
        if let thinking = thinkingConfig(effort: thinkingEffort, showsThoughts: true, model: model) {
            body["generationConfig"] = ["thinkingConfig": thinking]
        }
        let declarations = toolDefinitions.compactMap(Self.declaration)
        if !declarations.isEmpty { body["tools"] = [["functionDeclarations": declarations]] }
        return try Self.serialize(body)
    }

    /// `temperature` 不发送：新模型不支持，其余的建议保持默认。
    func buildNonStreamingRequestBody(
        messages: [[String: Any]],
        model: String,
        maxTokens: Int?,
        temperature: Double?,
        reasoningEffort: String?
    ) throws -> Data {
        var body = body(messages: messages, model: model)
        var config: [String: Any] = [:]
        // 思考也算在这个上限里，不留余量的话可能还没写正文就用完了
        config["maxOutputTokens"] = maxTokens.map { $0 + 8_000 }
        config["thinkingConfig"] = thinkingConfig(effort: reasoningEffort, showsThoughts: false, model: model)
        if !config.isEmpty { body["generationConfig"] = config }
        return try Self.serialize(body)
    }

    private func body(messages: [[String: Any]], model: String) -> [String: Any] {
        var conversation = GeminiConversation(usesCallIDs: Self.version(of: model) >= 3)
        messages.forEach { conversation.append($0) }
        var body: [String: Any] = ["contents": conversation.contents]
        let system = messages.filter { $0["role"] as? String == "system" }.compactMap { $0["content"] as? String }
        if !system.isEmpty { body["systemInstruction"] = ["parts": system.map { ["text": $0] }] }
        return body
    }

    /// Gemini 3 起力度分档，2.5 指定 token 数，更早的模型不会思考、也不接受这个设置。
    private func thinkingConfig(effort: String?, showsThoughts: Bool, model: String) -> [String: Any]? {
        let version = Self.version(of: model)
        guard version >= 2.5, thinkingRejections < 2 else { return nil }
        var config: [String: Any] = showsThoughts ? ["includeThoughts": true] : [:]
        if let effort, thinkingRejections == 0 {
            if version < 3 {
                config["thinkingBudget"] = ["medium": 8_192, "high": 24_576][effort] ?? 1_024
            } else {
                // 不是所有模型都能关闭思考，low 是都支持的最低一档
                config["thinkingLevel"] = effort == "none" ? "LOW" : effort.uppercased()
            }
        }
        return config.isEmpty ? nil : config
    }

    /// 模型名里的版本号，如 gemini-2.5-pro 是 2.5。没有写版本号的都是新模型。
    private static func version(of model: String) -> Double {
        model.lowercased().firstMatch(of: /gemini-(\d+(?:\.\d+)?)/).flatMap { Double($0.1) } ?? .infinity
    }

    private static func declaration(from definition: [String: Any]) -> [String: Any]? {
        guard let function = definition["function"] as? [String: Any], let name = function["name"] else { return nil }
        var declaration: [String: Any] = ["name": name, "description": function["description"] ?? ""]
        // 没有参数的工具不能带空的参数表
        if let parameters = function["parameters"] as? [String: Any], (parameters["properties"] as? [String: Any])?.isEmpty == false {
            declaration["parametersJsonSchema"] = parameters
        }
        return declaration
    }

    func adjusted(after error: AIServiceError) -> (any APIFormatStrategy)? {
        guard case .apiError(_, let message) = error, thinkingRejections < 2,
              message.lowercased().contains(/thinking.?(level|budget|config)|thinking is not|support thinking/) else { return nil }
        var adjusted = self
        adjusted.thinkingRejections += 1
        return adjusted
    }

    // MARK: - 响应

    func makeStreamParser(source: ProviderReplay.Source) -> any StreamResponseParser {
        GeminiStreamParser(source: source)
    }

    func parseNonStreamingContent(from data: Data) throws -> String {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let finishReason = (json["candidates"] as? [[String: Any]])?.first?["finishReason"] as? String
        let text = Self.parts(of: json).filter { $0["thought"] as? Bool != true }.compactMap { $0["text"] as? String }
            .joined().trimmingCharacters(in: .whitespacesAndNewlines)
        // 没写完或者被拦下的回复不能当成结果
        guard finishReason ?? "STOP" == "STOP", !text.isEmpty else { throw AIServiceError.invalidResponse }
        return text
    }

    /// 签名丢了，或者是别的模型发起的调用时，Google 规定用这个值代替。
    static let placeholderSignature = "skip_thought_signature_validator"

    /// 响应里模型的输出。
    static func parts(of response: [String: Any]) -> [[String: Any]] {
        let candidate = (response["candidates"] as? [[String: Any]])?.first
        return (candidate?["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
    }
}

// MARK: - 对话

/// GeminiConversation：把应用内的消息逐条转换成 `contents`。
private nonisolated struct GeminiConversation {
    private struct Turn {
        let role: String
        let isToolResult: Bool
        var parts: [[String: Any]]
    }

    /// Gemini 3 之前的模型不使用调用 ID，按顺序对应。
    let usesCallIDs: Bool
    private var turns: [Turn] = []
    private var toolNames: [String: String] = [:]
    /// 发出去的调用里写了的 ID。结果带不带 ID 要和调用一致。
    private var sentCallIDs: Set<String> = []

    init(usesCallIDs: Bool) {
        self.usesCallIDs = usesCallIDs
    }

    var contents: [[String: Any]] {
        var turns = turns
        // 对话必须由用户开始
        if turns.first?.role == "model" {
            turns.insert(Turn(role: "user", isToolResult: false, parts: [["text": "[Earlier messages are not shown.]"]]), at: 0)
        }
        return turns.map { ["role": $0.role, "parts": $0.parts] }
    }

    mutating func append(_ message: [String: Any]) {
        let text = message["content"] as? String ?? ""
        switch message["role"] as? String {
        case "user": add(text.isEmpty ? [] : [["text": text]], from: "user")
        case "assistant": add(reply(message, text: text), from: "model")
        case "tool": add([toolResult(message, text: text)], from: "user", isToolResult: true)
        default: break
        }
    }

    /// 同一方连续的内容合成一条。只有工具结果例外：同一条里不能再有别的文字。
    private mutating func add(_ parts: [[String: Any]], from role: String, isToolResult: Bool = false) {
        guard !parts.isEmpty else { return }
        if let last = turns.last, last.role == role, last.isToolResult == isToolResult {
            turns[turns.count - 1].parts += parts
        } else {
            turns.append(Turn(role: role, isToolResult: isToolResult, parts: parts))
        }
    }

    private mutating func reply(_ message: [String: Any], text: String) -> [[String: Any]] {
        var parts: [[String: Any]] = text.isEmpty ? [] : [["text": text]]
        for call in message["tool_calls"] as? [[String: Any]] ?? [] {
            guard let id = call["id"] as? String, let function = call["function"] as? [String: Any],
                  let name = function["name"] as? String else { continue }
            toolNames[id] = name
            let arguments = Data((function["arguments"] as? String ?? "").utf8)
            var functionCall: [String: Any] = ["name": name, "args": (try? JSONSerialization.jsonObject(with: arguments)) ?? [String: Any]()]
            if usesCallIDs { functionCall["id"] = id }
            parts.append(["functionCall": functionCall])
        }
        // 原始输出里已经包含这次回复的文字和工具调用
        if let original = message[MessageBuilder.providerItemsKey] as? [[String: Any]] { parts = original }
        // 每次回复的第一个调用必须有签名
        if let first = parts.firstIndex(where: { $0["functionCall"] != nil }), parts[first]["thoughtSignature"] == nil {
            parts[first]["thoughtSignature"] = GeminiFormatStrategy.placeholderSignature
        }
        sentCallIDs.formUnion(parts.compactMap { ($0["functionCall"] as? [String: Any])?["id"] as? String })
        return parts
    }

    private func toolResult(_ message: [String: Any], text: String) -> [String: Any] {
        let id = message["tool_call_id"] as? String ?? ""
        let key = message[MessageBuilder.failedResultKey] == nil ? "output" : "error"
        var response: [String: Any] = ["name": toolNames[id] ?? "", "response": [key: text]]
        if sentCallIDs.contains(id) { response["id"] = id }
        return ["functionResponse": response]
    }
}
