/// 文件说明：APIFormatStrategy，抽象不同 AI 接口在请求和响应格式上的差异。
import Foundation

/// APIFormatStrategy：
/// 应用内的消息统一是 Chat Completions 格式（见 `MessageBuilder`），由各实现转换成自己的格式。
/// 重试和断线处理与格式无关，见 `AIRequestExecutor`。
nonisolated protocol APIFormatStrategy: Hashable, Sendable {
    /// 由用户填写的地址得到实际请求的地址。
    func requestURL(endpoint: String, model: String, streaming: Bool) -> URL?

    /// 设置该格式所需的 HTTP 认证头。
    func setAuthHeaders(on request: inout URLRequest, apiKey: String)

    /// 构建流式请求体。
    func buildStreamingRequestBody(
        messages: [[String: Any]],
        model: String,
        toolDefinitions: [[String: Any]]
    ) throws -> Data

    /// 构建非流式请求体（记忆提取、压缩摘要等）。
    /// - Parameter reasoningEffort: 推理力度（"none"/"low"/"medium"/"high"），nil 表示不设置。
    func buildNonStreamingRequestBody(
        messages: [[String: Any]],
        model: String,
        maxTokens: Int?,
        temperature: Double?,
        reasoningEffort: String?
    ) throws -> Data

    /// 解析一次流式回复。`source` 用来标记之后要原样发回的输出。
    func makeStreamParser(source: ProviderReplay.Source) -> any StreamResponseParser

    /// 解析非流式响应中的文本内容。
    func parseNonStreamingContent(from data: Data) throws -> String

    /// 端点拒绝了请求的写法时，返回可能被接受的另一种，通常是不再发送某个参数。
    /// 与写法无关的错误，或者已经换过，返回 nil。
    func adjusted(after error: AIServiceError) -> (any APIFormatStrategy)?

    /// 这么久没有收到任何数据就算超时（秒）。
    var idleTimeout: TimeInterval { get }
}

nonisolated extension APIFormatStrategy {
    var idleTimeout: TimeInterval { 120 }

    /// 解析用户填的地址：没有写协议时按 https，去掉末尾多余的斜杠。
    static func components(of endpoint: String) -> URLComponents? {
        let text = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: text.contains("://") ? text : "https://" + text) else { return nil }
        while components.path.hasSuffix("/") { components.path.removeLast() }
        return components
    }

    /// 用户填的可能只到 `/v1`，也可能是完整地址，还可能是切换格式之前留下的另一种接口的地址。
    /// - Parameters:
    ///   - path: 这种格式的接口路径，如 `/chat/completions`。
    ///   - accepted: 以其中之一结尾时就是完整地址，原样使用。
    static func requestURL(endpoint: String, path: String, accepted: [String]) -> URL? {
        guard var components = components(of: endpoint) else { return nil }
        var base = components.path
        if !accepted.contains(where: { base.lowercased().hasSuffix($0) }) {
            // 版本号已经在 `path` 里时不要重复
            let endings = ["/chat/completions", "/responses", "/messages"] + (path.hasPrefix("/v1/") ? ["/v1"] : [])
            for ending in endings where base.lowercased().hasSuffix(ending) {
                base.removeLast(ending.count)
            }
            base += path
        }
        components.path = base
        return components.url
    }

    /// `.sortedKeys` 让相同的内容每次都序列化成相同的字节，服务商的提示缓存才能命中
    ///（Swift 字典的遍历顺序每次启动都不同）。
    static func serialize(_ body: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }
}

/// StreamResponseParser：
/// 把服务商的流式事件逐条转换为 `StreamingDelta`。没有 I/O，可以直接用事件序列测试。
nonisolated protocol StreamResponseParser {
    /// 处理一条事件，返回可以立即交出的内容。
    mutating func handle(event: String?, json: [String: Any]) -> [StreamingDelta]

    /// 不会再有事件时调用，返回还没有交出的内容（通常是工具调用），以 `.done` 结尾。
    mutating func finish() -> [StreamingDelta]

    /// 已经收到结束事件，不用再读。
    var isFinished: Bool { get }

    /// 到目前为止的回复是否完整。连接关闭时仍不完整，说明是中途断开的。
    var isComplete: Bool { get }
}

nonisolated extension StreamResponseParser {
    /// 回复因内容安全策略停止、又没有任何正文时显示的说明（英文：会作为 assistant 文本回放给模型）。
    static var refusalNotice: String { "[The provider's safety filter stopped this reply.]" }
}
