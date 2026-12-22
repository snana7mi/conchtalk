/// 文件说明：RetryPolicy，决定失败的 AI 请求要不要重试、等多久。
import Foundation

/// RequestFailure：一次请求失败的原因。
nonisolated struct RequestFailure: Error {
    enum Kind: Hashable {
        /// 重试也不会成功，例如密钥无效、参数错误、余额不足。
        case permanent
        /// 服务商暂时处理不了：限流、过载、内部错误，或者连不上它的服务器。
        case busy
        /// 手机没有网络，或者连接还没得到回应就断了。
        case offline
        /// 已经开始回复，但中途断开、等到超时，或者什么内容都没有。
        case incomplete
    }

    let kind: Kind
    /// 最终要告诉用户的错误。
    let error: any Error
    /// 服务商要求至少等待多久（秒）。
    var requestedDelay: TimeInterval = 0
}

nonisolated extension RequestFailure {
    /// 服务商返回了错误状态码。
    init(response: HTTPURLResponse, body: Data) {
        let status = response.statusCode
        let error = AIServiceError(statusCode: status, body: body)
        let isTemporary = [408, 409, 425, 429].contains(status) || status >= 500
        let forbidsRetry = response.value(forHTTPHeaderField: "x-should-retry") == "false"
            || Self.isAccountProblem(body)
        self.init(
            kind: isTemporary && !forbidsRetry ? .busy : .permanent,
            error: error,
            requestedDelay: Self.requestedDelay(response: response, body: body)
        )
    }

    /// 请求途中抛出的错误，或者流里收到的错误事件。
    /// - Parameter hadResponse: 是否已经开始收到回复。
    init(_ error: any Error, hadResponse: Bool) {
        let kind: Kind = switch error {
        case let error as URLError: Self.kind(of: error, hadResponse: hadResponse)
        case AIServiceError.apiError(let status, _): status == 429 || status >= 500 ? .busy : .permanent
        default: .permanent
        }
        self.init(kind: kind, error: error)
    }

    private static func kind(of error: URLError, hadResponse: Bool) -> Kind {
        switch error.code {
        case .timedOut: .incomplete
        case .networkConnectionLost, .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive:
            hadResponse ? .incomplete : .offline
        case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost: .busy
        case .cancelled, .badURL, .unsupportedURL, .userAuthenticationRequired, .appTransportSecurityRequiresSecureConnection: .permanent
        default: hadResponse ? .incomplete : .permanent
        }
    }

    /// 余额不足也用 429 表示，等多久都没有用。
    private static func isAccountProblem(_ body: Data) -> Bool {
        let text = String(decoding: body.prefix(4_000), as: UTF8.self).lowercased()
        return ["insufficient_quota", "credit_balance", "spend_limit", "usage_limit_exceeded", "billing_hard_limit"]
            .contains { text.contains($0) }
    }

    private static func requestedDelay(response: HTTPURLResponse, body: Data) -> TimeInterval {
        if let milliseconds = response.value(forHTTPHeaderField: "Retry-After-Ms").flatMap(Double.init) {
            return milliseconds / 1_000
        }
        if let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) {
            return seconds
        }
        // Gemini 写在正文里："retryDelay": "12s"
        let text = String(decoding: body.prefix(8_000), as: UTF8.self)
        return text.firstMatch(of: /"retryDelay"\s*:\s*"([\d.]+)s"/).flatMap { Double($0.1) } ?? 0
    }
}

/// RetryPolicy：各种暂时性故障各重试几次、每次等多久（秒）。
nonisolated struct RetryPolicy: Sendable {
    var busy: [TimeInterval] = [1, 2, 4]
    /// 切换 Wi-Fi、从后台回来都会断一下，多等一会儿通常能接上。
    var offline: [TimeInterval] = [1, 2, 4, 8, 15]
    /// 重新生成要再花一次费用，只试两次。
    var incomplete: [TimeInterval] = [1, 2]
    /// 服务商要求等待的时间超过这个值就不等了，直接把错误告诉用户。
    var longestWait: TimeInterval = 30

    /// 没有人在等结果的后台请求，试一次就够。
    static let background = RetryPolicy(busy: [2], offline: [2], incomplete: [])

    fileprivate func delays(for kind: RequestFailure.Kind) -> [TimeInterval] {
        switch kind {
        case .permanent: []
        case .busy: busy
        case .offline: offline
        case .incomplete: incomplete
        }
    }
}

/// RetryProgress：一次请求里各种故障已经重试了几次。
nonisolated struct RetryProgress {
    let policy: RetryPolicy
    private var attempts: [RequestFailure.Kind: Int] = [:]

    init(policy: RetryPolicy) {
        self.policy = policy
    }

    func canRetry(_ kind: RequestFailure.Kind) -> Bool {
        attempts[kind, default: 0] < policy.delays(for: kind).count
    }

    /// 重试之前要等多久；不该再试时返回 nil。
    mutating func nextDelay(after failure: RequestFailure) -> TimeInterval? {
        guard canRetry(failure.kind), failure.requestedDelay <= policy.longestWait else { return nil }
        let delay = policy.delays(for: failure.kind)[attempts[failure.kind, default: 0]]
        attempts[failure.kind, default: 0] += 1
        // 错开一点，避免同时失败的请求又同时重试
        return max(delay * Double.random(in: 1...1.25), failure.requestedDelay)
    }
}
