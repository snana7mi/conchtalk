/// 文件说明：OpenAIResponsesFormatStrategy，OpenAI Responses 接口的线上格式实现。
import Foundation

/// OpenAIResponsesFormatStrategy：
/// 适用于 OpenAI，以及提供同样接口的 DeepSeek、xAI、OpenRouter 等。
/// OpenAI 较新的模型只有在这个接口里才能一边思考一边调用工具。
/// 对话不保存在服务商那里（`store: false`），推理内容由服务商加密后交给 App，下一步再带回去。
nonisolated struct OpenAIResponsesFormatStrategy: APIFormatStrategy {
    /// 用户选择的推理力度；nil 不发送，由模型决定。
    let reasoningEffort: String?

    /// 有的模型或账号不接受、可以不发的参数。
    private enum OptionalParameter: Hashable {
        /// 推理摘要。OpenAI 要求组织通过验证才能用。
        case summary
        /// 带回加密的推理内容。不会推理的模型不接受。
        case encryptedReasoning
        case maxOutputTokens
    }

    private var rejected: Set<OptionalParameter> = []
    private var effortRejections = 0

    init(reasoningEffort: String? = nil) {
        self.reasoningEffort = reasoningEffort
    }

    // MARK: - 请求

    /// 高力度的推理可能几分钟没有任何输出。
    var idleTimeout: TimeInterval { 300 }

    func requestURL(endpoint: String, model: String, streaming: Bool) -> URL? {
        Self.requestURL(endpoint: endpoint, path: "/responses", accepted: ["/responses"])
    }

    func setAuthHeaders(on request: inout URLRequest, apiKey: String) {
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("ConchTalk", forHTTPHeaderField: "X-Title")
    }

    func buildStreamingRequestBody(
        messages: [[String: Any]],
        model: String,
        toolDefinitions: [[String: Any]]
    ) throws -> Data {
        var body = commonBody(messages: messages, model: model, effort: reasoningEffort)
        body["stream"] = true
        if !toolDefinitions.isEmpty { body["tools"] = toolDefinitions.compactMap(Self.tool) }
        return try Self.serialize(body)
    }

    /// `temperature` 不发送：推理模型不接受。
    func buildNonStreamingRequestBody(
        messages: [[String: Any]],
        model: String,
        maxTokens: Int?,
        temperature: Double?,
        reasoningEffort: String?
    ) throws -> Data {
        var body = commonBody(messages: messages, model: model, effort: reasoningEffort)
        if let maxTokens, !rejected.contains(.maxOutputTokens) {
            // 推理也算在这个上限里，不留余量的话可能还没写正文就用完了
            body["max_output_tokens"] = maxTokens + 8_000
        }
        return try Self.serialize(body)
    }

    private func commonBody(messages: [[String: Any]], model: String, effort: String?) -> [String: Any] {
        var body: [String: Any] = ["model": model, "input": messages.flatMap(Self.inputItems), "store": false]
        var reasoning: [String: Any] = [:]
        if !rejected.contains(.summary) { reasoning["summary"] = "auto" }
        reasoning["effort"] = accepted(effort)
        if !reasoning.isEmpty { body["reasoning"] = reasoning }
        if !rejected.contains(.encryptedReasoning) { body["include"] = ["reasoning.encrypted_content"] }
        return body
    }

    /// 有的模型不能关闭推理，这时用最低的力度；再不接受就不指定。
    private func accepted(_ effort: String?) -> String? {
        switch effortRejections {
        case 0: effort
        case 1 where effort == "none": "low"
        default: nil
        }
    }

    // MARK: - 格式转换

    /// 应用内的一条消息对应的输入项。
    private static func inputItems(from message: [String: Any]) -> [[String: Any]] {
        guard let role = message["role"] as? String else { return [] }
        let text = message["content"] as? String ?? ""
        if role == "tool" {
            return [["type": "function_call_output", "call_id": message["tool_call_id"] as? String ?? "", "output": text]]
        }
        // 原始输出里已经包含这次回复的文字和工具调用
        if let items = message[MessageBuilder.providerItemsKey] as? [[String: Any]] { return items }

        let calls = (message["tool_calls"] as? [[String: Any]] ?? []).compactMap { call -> [String: Any]? in
            guard let id = call["id"], let function = call["function"] as? [String: Any], let name = function["name"] else { return nil }
            return ["type": "function_call", "call_id": id, "name": name, "arguments": function["arguments"] ?? "{}"]
        }
        return (text.isEmpty ? [] : [["role": role, "content": text]]) + calls
    }

    private static func tool(from definition: [String: Any]) -> [String: Any]? {
        guard var tool = definition["function"] as? [String: Any] else { return nil }
        tool["type"] = "function"
        // 不写的话服务商会尝试严格模式，把可选参数也当成必填
        tool["strict"] = false
        return tool
    }

    // MARK: - 被拒绝的参数

    func adjusted(after error: AIServiceError) -> (any APIFormatStrategy)? {
        guard case .apiError(_, let message) = error else { return nil }
        let text = message.lowercased()
        var adjusted = self

        func drop(_ parameter: OptionalParameter, when keywords: [String]) -> Bool {
            keywords.contains { text.contains($0) } && adjusted.rejected.insert(parameter).inserted
        }
        if drop(.summary, when: ["reasoning.summary", "reasoning summar"])
            || drop(.encryptedReasoning, when: ["encrypted content is not supported", "'include'", "param: include"])
            || drop(.maxOutputTokens, when: ["max_output_tokens"]) {
            return adjusted
        }
        if text.contains("effort"), effortRejections < 2 {
            adjusted.effortRejections += 1
            return adjusted
        }
        return nil
    }

    // MARK: - 响应

    func makeStreamParser(source: ProviderReplay.Source) -> any StreamResponseParser {
        OpenAIResponsesStreamParser(source: source)
    }

    func parseNonStreamingContent(from data: Data) throws -> String {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let items = json?["output"] as? [[String: Any]] ?? []
        let isRefusal = items.contains { ($0["content"] as? [[String: Any]])?.contains { $0["refusal"] != nil } == true }
        let text = Self.outputText(of: items).trimmingCharacters(in: .whitespacesAndNewlines)
        // 没写完或者拒绝回答的回复不能当成结果
        guard json?["status"] as? String != "incomplete", !isRefusal, !text.isEmpty else { throw AIServiceError.invalidResponse }
        return text
    }

    /// 输出项里给用户看的文字。
    static func outputText(of items: [[String: Any]]) -> String {
        items.filter { $0["type"] as? String == "message" }
            .flatMap { $0["content"] as? [[String: Any]] ?? [] }
            .compactMap { $0["text"] as? String ?? $0["refusal"] as? String }
            .joined(separator: "\n\n")
    }
}
