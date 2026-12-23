/// 文件说明：AIServiceError，AI 请求失败的原因。
import Foundation

/// AIServiceError：表示 AI 请求构建、网络调用或响应解析阶段的失败原因。
nonisolated enum AIServiceError: LocalizedError {
    case apiKeyMissing
    case endpointMissing
    case modelMissing
    case invalidResponse
    case apiError(statusCode: Int, message: String)

    /// 适用于界面展示的错误文案。
    var errorDescription: String? {
        switch self {
        case .apiKeyMissing:
            return String(
                localized: "API Key not configured. Go to Settings to add your own API key.",
                bundle: LanguageSettings.currentBundle
            )
        case .endpointMissing:
            return String(
                localized: "AI endpoint not configured. Go to Settings to add your own endpoint.",
                bundle: LanguageSettings.currentBundle
            )
        case .modelMissing:
            return String(
                localized: "Model not configured. Go to Settings to choose a model.",
                bundle: LanguageSettings.currentBundle
            )
        case .invalidResponse:
            return String(
                localized: "Invalid response from AI service",
                bundle: LanguageSettings.currentBundle
            )
        case .apiError(let code, let message):
            let format = String(
                localized: "AI API error (%lld): %@",
                bundle: LanguageSettings.currentBundle
            )
            return String(
                format: format,
                locale: LanguageSettings.currentLocale,
                Int64(code),
                message
            )
        }
    }
}

// MARK: - 从响应构造

nonisolated extension AIServiceError {
    /// 从错误响应里取出说明。
    init(statusCode: Int, body: Data) {
        if let message = Self.message(inBody: body) {
            self = .apiError(statusCode: statusCode, message: message)
            return
        }
        // 网关出错时返回的往往是网页，不适合显示
        let text = String(decoding: body.prefix(2_000), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        self = .apiError(
            statusCode: statusCode,
            message: text.isEmpty || text.hasPrefix("<") ? HTTPURLResponse.localizedString(forStatusCode: statusCode) : text
        )
    }

    /// 流式回复中途收到的错误。没有 HTTP 状态码，从错误类型推断，用来决定能不能重试。
    init(streamEvent json: [String: Any]) {
        let error = json["error"] as? [String: Any] ?? json
        let kind = [error["type"], error["code"], error["status"]].compactMap { $0 as? String }.joined(separator: " ").lowercased()
        let statusCode: Int = if let code = error["code"] as? Int, (400...599).contains(code) {
            code
        } else if let known = Self.statusCodes.first(where: { kind.contains($0.keyword) }) {
            known.statusCode
        } else {
            500
        }
        self = .apiError(statusCode: statusCode, message: Self.message(in: json) ?? "Unknown stream error")
    }

    /// 从服务返回的 JSON 里取出错误说明。不是 JSON，或者里面没有说明时返回 nil。
    static func message(inBody body: Data) -> String? {
        object(from: body).flatMap(message)
    }

    private static let statusCodes: [(keyword: String, statusCode: Int)] = [
        ("overloaded", 529), ("rate_limit", 429), ("slow_down", 429), ("quota", 402), ("billing", 402), ("credit", 402),
        ("spend_limit", 402), ("usage_limit", 402), ("invalid", 400), ("context_length", 400),
        ("authentication", 401), ("permission", 403), ("not_found", 404), ("timeout", 504),
    ]

    private static func object(from body: Data) -> [String: Any]? {
        let json = try? JSONSerialization.jsonObject(with: body)
        // Gemini 有时把错误包在数组里
        return json as? [String: Any] ?? (json as? [[String: Any]])?.first
    }

    /// 各家都把说明放在 `error` 里，只是有的是对象，有的直接是文本。
    private static func message(in object: [String: Any]) -> String? {
        let error = object["error"]
        let details = error as? [String: Any] ?? object
        let candidates = [details["message"], error, object["message"], object["detail"]]
        guard let message = candidates.lazy.compactMap({ $0 as? String }).first(where: { !$0.isEmpty }) else { return nil }
        // OpenRouter 的说明只有「服务商返回了错误」，原因在它转述的原文里
        if let cause = Self.cause(in: (details["metadata"] as? [String: Any])?["raw"]) { return "\(message): \(cause)" }
        // OpenAI 的说明里不一定写出是哪个参数，例如只说不支持 'none'
        guard let parameter = details["param"] as? String, !parameter.isEmpty, !message.contains(parameter) else { return message }
        return "\(message) [param: \(parameter)]"
    }

    private static func cause(in raw: Any?) -> String? {
        if let object = raw as? [String: Any] { return message(in: object) }
        guard let text = raw as? String, !text.isEmpty else { return nil }
        return object(from: Data(text.utf8)).flatMap(message) ?? String(text.prefix(2_000))
    }
}

// MARK: - 请求被拒绝的原因

nonisolated extension AIServiceError {
    /// 端点不接受请求的写法或者某个参数，换一种写法也许可以。
    var isRejection: Bool {
        guard case .apiError(let statusCode, _) = self else { return false }
        return [400, 404, 422].contains(statusCode) && !isContextOverflow
    }

    /// 是否因为内容超过了模型的上下文窗口而被拒绝。各家没有统一的错误码，只能看文字。
    var isContextOverflow: Bool {
        guard case .apiError(let statusCode, let message) = self else { return false }
        if statusCode == 413 { return true }
        let text = message.lowercased()
        // 限流的说明里也会提到 token 数
        guard statusCode != 429, !text.contains("rate limit"), !text.contains("please wait") else { return false }
        return Self.overflowPhrases.contains { text.contains($0) }
    }

    private static let overflowPhrases = [
        "prompt is too long", "prompt too long", "input is too long", "prompt exceeds max length",
        "context window", "context length", "context_length_exceeded", "context limit", "context size",
        "maximum prompt length", "maximum number of tokens", "maximum allowed input length",
        "reduce the length of the messages", "model token limit", "token limit exceeded", "too many tokens",
        "range of input length should be",
    ]
}
