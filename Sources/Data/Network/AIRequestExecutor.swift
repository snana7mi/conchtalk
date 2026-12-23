/// 文件说明：AIRequestExecutor，发送 AI 请求，处理写法修正、重试和断线。
import Foundation

/// AIRequestExecutor：
/// 所有接口格式共用。自有端点只在这一层重试（PCC 在 `RoutingAIService`），上层拿到的错误都是重试过、或者重试也没用的。
nonisolated struct AIRequestExecutor: Sendable {
    let session: URLSession
    var retryPolicy = RetryPolicy()
    var backgroundPolicy = RetryPolicy.background
    private let memory = StrategyMemory()

    init(session: URLSession, retryPolicy: RetryPolicy = RetryPolicy()) {
        self.session = session
        self.retryPolicy = retryPolicy
    }

    /// 发送流式请求，把回复逐段交给 `continuation`，以 `.done` 或 `.error` 结束。
    func stream(
        _ request: AIRequest,
        toolDefinitions: [[String: Any]],
        to continuation: AsyncStream<StreamingDelta>.Continuation
    ) async {
        do {
            try await perform(request, isStreaming: true, onRetry: { continuation.yield(.retrying) }) { request, isLastChance in
                try await receive(request, toolDefinitions: toolDefinitions, acceptsPartial: isLastChance, continuation: continuation)
            }
            continuation.yield(.done)
        } catch {
            continuation.yield(.error(error))
        }
    }

    /// 发送非流式请求，返回回复的文本。用于记忆提取、压缩摘要等后台工作，所以关掉推理，省时间也省费用。
    func complete(_ request: AIRequest, maxTokens: Int) async throws -> String {
        do {
            return try await complete(request, maxTokens: maxTokens, reasoningEffort: "none")
        } catch let error as AIServiceError where error.isRejection {
            // 有的模型不能关掉推理，说明又各写各的。只要请求被拒绝，就不带这个参数再试一次
            return try await complete(request, maxTokens: maxTokens, reasoningEffort: nil)
        }
    }

    private func complete(_ request: AIRequest, maxTokens: Int, reasoningEffort: String?) async throws -> String {
        try await perform(request, isStreaming: false) { request, _ in
            let config = request.config
            let body = try config.strategy.buildNonStreamingRequestBody(
                messages: request.messages(request.options),
                model: config.modelName,
                maxTokens: maxTokens,
                temperature: 0.3,
                reasoningEffort: reasoningEffort
            )
            let (data, response) = try await session.data(for: config.urlRequest(streaming: false, body: body))
            guard let response = response as? HTTPURLResponse else { throw AIServiceError.invalidResponse }
            guard (200...299).contains(response.statusCode) else { throw RequestFailure(response: response, body: data) }
            return try config.strategy.parseNonStreamingContent(from: data)
        }
    }

    // MARK: - 重试

    /// 反复尝试直到成功：端点不接受的写法换掉再发，暂时性的故障等一会儿再发。
    /// - Parameter attempt: `isLastChance` 为 true 时，回复不完整也不会再重试了。
    private func perform<Output>(
        _ request: AIRequest,
        isStreaming: Bool,
        onRetry: () -> Void = {},
        attempt: (AIRequest, _ isLastChance: Bool) async throws -> Output
    ) async throws -> Output {
        let original = request.config
        var request = request
        request.config.strategy = memory.strategy(for: original, isStreaming: isStreaming)
        var retries = RetryProgress(policy: isStreaming ? retryPolicy : backgroundPolicy)
        while true {
            do {
                let output = try await attempt(request, !retries.canRetry(.incomplete))
                memory.remember(request.config.strategy, for: original, isStreaming: isStreaming)
                return output
            } catch {
                try Task.checkCancellation()
                let failure = error as? RequestFailure ?? RequestFailure(error, hadResponse: false)
                if request.adjust(after: failure.error) { continue }
                guard let delay = retries.nextDelay(after: failure) else { throw failure.error }
                #if DEBUG
                print("[AIRequestExecutor] \(failure.kind), retrying in \(String(format: "%.1f", delay)) s: \(failure.error)")
                #endif
                onRetry()
                try await Task.sleep(for: .seconds(delay))
            }
        }
    }

    // MARK: - 接收

    /// 发送一次请求并收完回复。没有收完、或者什么都没收到时抛出 `.incomplete`。
    private func receive(
        _ request: AIRequest,
        toolDefinitions: [[String: Any]],
        acceptsPartial: Bool,
        continuation: AsyncStream<StreamingDelta>.Continuation
    ) async throws {
        let config = request.config
        let body = try config.strategy.buildStreamingRequestBody(
            messages: request.messages(request.options),
            model: config.modelName,
            toolDefinitions: toolDefinitions
        )
        let (bytes, response) = try await session.bytes(for: config.urlRequest(streaming: true, body: body))
        guard let response = response as? HTTPURLResponse else { throw AIServiceError.invalidResponse }
        guard (200...299).contains(response.statusCode) else {
            throw RequestFailure(response: response, body: await Self.errorBody(bytes))
        }

        var hasOutput = false
        func forward(_ deltas: [StreamingDelta]) throws {
            for delta in deltas {
                switch delta {
                case .error(let error): throw error
                case .done: continue
                case .content, .toolCall: hasOutput = true
                case .reasoning, .retrying, .usage: break
                }
                continuation.yield(delta)
            }
        }

        do {
            var parser = config.strategy.makeStreamParser(source: config.replaySource)
            let isComplete = try await read(bytes) { event in
                try forward(parser.handle(event: event.name, json: event.json))
                return parser.isFinished
            }
            guard isComplete || parser.isComplete || acceptsPartial else {
                throw RequestFailure(kind: .incomplete, error: URLError(.networkConnectionLost))
            }
            try forward(parser.finish())
        } catch {
            throw error as? RequestFailure ?? RequestFailure(error, hadResponse: true)
        }
        if !hasOutput, !acceptsPartial {
            throw RequestFailure(kind: .incomplete, error: AIServiceError.invalidResponse)
        }
    }

    /// 逐条读取事件，直到收到结束标记或 `handle` 返回 true。
    /// - Returns: 是否收到了明确的结束。为 false 时连接是自己关闭的。
    private func read(_ bytes: URLSession.AsyncBytes, handle: (ServerSentEvent) throws -> Bool) async throws -> Bool {
        var events = ServerSentEventParser()
        for try await byte in bytes {
            guard let event = events.consume(byte) else { continue }
            if try event.name == ServerSentEvent.doneMarker || handle(event) { return true }
        }
        guard let last = events.finish() else { return false }
        return try last.name == ServerSentEvent.doneMarker || handle(last)
    }

    /// 错误响应的正文。读到一半断开也没关系，有多少算多少。
    private static func errorBody(_ bytes: URLSession.AsyncBytes) async -> Data {
        var body = Data()
        do {
            for try await byte in bytes where body.count < 64_000 { body.append(byte) }
        } catch {}
        return body
    }
}
