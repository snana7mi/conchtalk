/// 文件说明：PCCFailure，Apple Private Cloud Compute 失败的原因，以及失败后重试还是改用自有端点。
import Foundation

/// PCCFailure：PCC 不可用或请求失败的原因（不依赖 FoundationModels，iOS 26 也可编译/测试）。
nonisolated enum PCCFailure: Equatable, Sendable {
    /// 设备不支持 Apple Intelligence。
    case deviceNotEligible
    /// Apple Intelligence 未开启或模型尚未就绪。
    case systemNotReady
    /// 当日额度已用完；`resetDate` 为系统给出的重置时间（可能缺失）。
    case quotaLimitReached(resetDate: Date?)
    /// 短时间内请求太多；`resetDate` 为系统给出的恢复时间（可能缺失）。
    case rateLimited(resetDate: Date?)
    /// 网络不可用或请求未能送达。
    case networkFailure
    /// PCC 服务暂时不可用，包括内部错误和请求被系统中断。
    case serviceUnavailable
    /// 等了太久，还没有得到回复。
    case timeout
    /// 服务正常，但回复是空的，或者里面的工具调用无法解析。
    case unusableReply

    /// 是否允许改用用户的自有端点。服务正常时不换，只重试。
    var allowsFallback: Bool { self != .unusableReply }
}

/// PCCServiceError：面向界面的 PCC 错误。
nonisolated struct PCCServiceError: LocalizedError, Equatable, Sendable {
    let failure: PCCFailure

    var errorDescription: String? {
        let bundle = LanguageSettings.currentBundle
        switch failure {
        case .deviceNotEligible:
            return String(localized: "This device doesn’t support Apple Intelligence, so Private Cloud Compute isn’t available. Choose Custom Endpoint in Settings.", bundle: bundle)
        case .systemNotReady:
            return String(localized: "Private Cloud Compute isn’t ready. Make sure Apple Intelligence is turned on, then try again.", bundle: bundle)
        case .quotaLimitReached(let resetDate):
            guard let resetDate else {
                return String(localized: "You’ve reached today’s Private Cloud Compute limit. Try again later.", bundle: bundle)
            }
            return String(
                format: String(localized: "You’ve reached today’s Private Cloud Compute limit. It resets %@.", bundle: bundle),
                locale: LanguageSettings.currentLocale,
                PCCServiceError.formatResetDate(resetDate)
            )
        case .networkFailure:
            return String(localized: "Couldn’t reach Private Cloud Compute. Check your network connection and try again.", bundle: bundle)
        case .serviceUnavailable, .rateLimited, .timeout:
            return String(localized: "Private Cloud Compute is temporarily unavailable. Try again later.", bundle: bundle)
        case .unusableReply:
            return String(localized: "Private Cloud Compute returned an empty or unreadable reply. Try sending the message again.", bundle: bundle)
        }
    }

    /// 重置时间的本地化展示（日期 + 时间，跟随应用语言）。
    static func formatResetDate(_ date: Date) -> String {
        date.formatted(
            Date.FormatStyle(date: .abbreviated, time: .shortened)
                .locale(LanguageSettings.currentLocale)
        )
    }
}

nonisolated extension RequestFailure {
    /// 按自有端点的重试规则归类 PCC 的失败。
    /// - Parameter hadOutput: 失败之前是否已经收到内容。
    init(_ error: PCCServiceError, hadOutput: Bool) {
        let kind: Kind = switch error.failure {
        case .deviceNotEligible, .systemNotReady, .quotaLimitReached: .permanent
        case .rateLimited, .serviceUnavailable: .busy
        case .networkFailure: hadOutput ? .incomplete : .offline
        case .timeout, .unusableReply: .incomplete
        }
        var delay: TimeInterval = 0
        if case .rateLimited(let resetDate?) = error.failure { delay = resetDate.timeIntervalSinceNow }
        self.init(kind: kind, error: error, requestedDelay: delay)
    }
}

/// PCCRecovery：一次请求在 PCC 上失败后怎么办。
nonisolated struct PCCRecovery {
    enum Step: Equatable {
        /// 等这么多秒，再请求一次 PCC。
        case retry(after: TimeInterval)
        /// 改用用户的自有端点。
        case useCustomEndpoint
        /// 没有别的办法，把错误告诉用户。
        case giveUp
    }

    private var retries: RetryProgress

    init(policy: RetryPolicy) {
        retries = RetryProgress(policy: policy)
    }

    /// 还没有输出时，有自有端点就直接换，不用等。已经输出过，或者没有自有端点时，先重试；重试用完了，能换再换。
    /// - Parameters:
    ///   - error: PCC 流产出的错误。
    ///   - hadOutput: 这一次是否已经向上层输出过正文、推理或工具调用。
    ///   - customEndpointConfigured: 用户是否配置了完整的自有端点。
    mutating func nextStep(after error: any Error, hadOutput: Bool, customEndpointConfigured: Bool) -> Step {
        // 其他错误和请求的内容有关（内容拦截、上下文超限），再发一次也一样
        guard let error = error as? PCCServiceError else { return .giveUp }
        let canSwitch = customEndpointConfigured && error.failure.allowsFallback
        if canSwitch, !hadOutput { return .useCustomEndpoint }
        if let delay = retries.nextDelay(after: RequestFailure(error, hadOutput: hadOutput)) { return .retry(after: delay) }
        return canSwitch ? .useCustomEndpoint : .giveUp
    }
}
