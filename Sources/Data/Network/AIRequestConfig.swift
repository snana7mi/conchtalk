/// 文件说明：AIRequestConfig，一次 AI 请求的配置和内容。
import Foundation

/// AIRequestConfig：
/// 封装单次 AI 请求所需的地址、认证信息、模型名和格式策略。
nonisolated struct AIRequestConfig {
    let format: APIFormat
    /// 用户填写的地址，由 `strategy` 补全。
    let endpoint: String
    let apiKey: String
    let modelName: String
    var strategy: any APIFormatStrategy

    var replaySource: ProviderReplay.Source {
        ProviderReplay.Source(format: format.rawValue, endpoint: endpoint, model: modelName)
    }

    func urlRequest(streaming: Bool, body: Data) throws -> URLRequest {
        guard let url = strategy.requestURL(endpoint: endpoint, model: modelName, streaming: streaming) else {
            throw AIServiceError.endpointMissing
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        strategy.setAuthHeaders(on: &request, apiKey: apiKey)
        request.timeoutInterval = strategy.idleTimeout
        request.httpBody = body
        return request
    }
}

/// AIRequest：
/// 一次请求的配置，加上生成消息的方法。端点不接受某种写法时，要换一种写法重新生成。
nonisolated struct AIRequest {
    var config: AIRequestConfig
    var options: MessageBuilderOptions
    let messages: (MessageBuilderOptions) -> [[String: Any]]
    private var triedHints: Set<ReasoningHint> = []

    init(config: AIRequestConfig, options: MessageBuilderOptions, messages: @escaping (MessageBuilderOptions) -> [[String: Any]]) {
        self.config = config
        self.options = options
        self.messages = messages
    }

    /// 端点拒绝了请求的写法时换一种，每种只换一次。与写法无关的错误返回 false。
    mutating func adjust(after error: any Error) -> Bool {
        guard let error = error as? AIServiceError,
              case .apiError(let status, let message) = error,
              [400, 404, 422].contains(status), !error.isContextOverflow else { return false }
        if let strategy = config.strategy.adjusted(after: error) {
            config.strategy = strategy
            return true
        }
        guard let hint = ReasoningHint(errorMessage: message), triedHints.insert(hint).inserted else { return false }
        options.includeReasoningOnToolCallMessages = hint == .add
        if hint == .remove {
            options.includeAnthropicThinkingBlocks = false
            options.replaySource = nil
        }
        return true
    }
}

/// ReasoningHint：历史里的推理内容不合要求时，该补上还是去掉。
nonisolated enum ReasoningHint: Sendable {
    case add, remove

    /// 从 400 错误的说明里判断；与推理内容无关时返回 nil。
    init?(errorMessage: String) {
        let text = errorMessage.lowercased()
        // Gemini 的签名、OpenAI 的加密推理：换了模型或账号就失效，去掉后可以重新开始
        if ["bound to a different conversation", "thought signature", "thought_signature", "encrypted_content", "encrypted content", "'reasoning' item", "required following item", "items are not persisted"]
            .contains(where: { text.contains($0) }) {
            self = .remove
            return
        }
        guard text.contains("reasoning_content") || text.contains("thinking") else { return nil }
        if text.contains("missing") || text.contains("must be passed back") {
            self = .add
        } else if ["not allowed", "invalid", "unexpected", "cannot be modified"].contains(where: { text.contains($0) }) {
            self = .remove
        } else {
            return nil
        }
    }
}
