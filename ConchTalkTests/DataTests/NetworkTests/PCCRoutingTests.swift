/// 文件说明：PCCRoutingTests，验证 AI 服务来源设置、PCC 失败后的处理与 RoutingAIService 的路由。
import Testing
@testable import ConchTalk
import Foundation

// MARK: - 测试替身

/// 可配置输出的最小 AI 服务替身，会记下收到的工具表。每次请求依次给出下一个回复，用完后重复最后一个。
private final class StubAIService: ToolScopableAIService, @unchecked Sendable {
    private let replies: [[StreamingDelta]]
    private let simpleResults: [Result<String, Error>]
    private(set) var streamCalls = 0
    /// 每次非流式请求的 `maxTokens`。
    private(set) var simpleLimits: [Int] = []
    private(set) var toolNames: [String] = []

    init(deltas replies: [StreamingDelta]..., simpleResults: Result<String, Error>...) {
        self.replies = replies
        self.simpleResults = simpleResults
    }

    func withToolRegistry(_ toolRegistry: ToolRegistryProtocol, trustedInstructions: String?) -> StubAIService {
        toolNames = toolRegistry.tools.map(\.name)
        return self
    }

    private func stream() -> AsyncStream<StreamingDelta> {
        let deltas = replies[min(streamCalls, replies.count - 1)]
        streamCalls += 1
        return AsyncStream { continuation in
            for delta in deltas { continuation.yield(delta) }
            continuation.finish()
        }
    }

    func sendMessageStreaming(_ message: String, conversationHistory: [Message], serverContext: String, serverID: UUID?, permissionLevel: PermissionLevel, serverName: String, serverCapabilities: ServerCapabilities) -> AsyncStream<StreamingDelta> { stream() }

    func sendToolResultStreaming(_ result: String, forToolCall: ToolCall, conversationHistory: [Message], serverContext: String, serverID: UUID?, permissionLevel: PermissionLevel, serverName: String, serverCapabilities: ServerCapabilities) -> AsyncStream<StreamingDelta> { stream() }

    func sendSimpleMessage(_ prompt: String, maxTokens: Int) async throws -> String {
        let result = simpleResults[min(simpleLimits.count, simpleResults.count - 1)]
        simpleLimits.append(maxTokens)
        return try result.get()
    }

    func estimateRequestOverheadTokens(serverContext: String, permissionLevel: PermissionLevel, serverName: String, serverCapabilities: ServerCapabilities) -> Int { 0 }
}

/// 上层收到的内容，写成便于比较的文字。
private func received(from stream: AsyncStream<StreamingDelta>) async -> [String] {
    var texts: [String] = []
    for await delta in stream {
        switch delta {
        case .content(let text), .reasoning(let text): texts.append(text)
        case .retrying: texts.append("retrying")
        case .done: texts.append("done")
        case .error(let error): texts.append("error: \((error as? PCCServiceError).map { "\($0.failure)" } ?? "\(error)")")
        case .toolCall, .usage: break
        }
    }
    return texts
}

// MARK: - 设置

@Suite("AIProviderSettings")
struct AIProviderSettingsTests {
    private func makeDefaults() -> UserDefaults {
        let name = "PCCRoutingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test("缺省为自有端点，保存后可读回")
    func roundTrip() {
        let defaults = makeDefaults()
        #expect(AIProviderSettings.load(defaults: defaults) == .customEndpoint)
        AIProviderSettings.save(.applePrivateCloudCompute, defaults: defaults)
        #expect(AIProviderSettings.load(defaults: defaults) == .applePrivateCloudCompute)
    }

    @Test("PCC 上下文预算 = 窗口 - 输出预留，且有下限")
    func contextBudget() {
        #expect(AIProviderSettings.pccContextBudget(contextSize: 32_768) == 32_768 - AIProviderSettings.pccOutputReserve)
        #expect(AIProviderSettings.pccContextBudget(contextSize: 1_000) == 4_000)
    }

    @Test("选用 PCC 时压缩预算使用缓存的 PCC 窗口")
    func maxContextTokensUsesPCCWindow() {
        let defaults = makeDefaults()
        defaults.set(128, forKey: "aiMaxContextTokensK")
        #expect(AISettings.loadMaxContextTokens(defaults: defaults) == 128_000)

        AIProviderSettings.save(.applePrivateCloudCompute, defaults: defaults)
        AIProviderSettings.storePCCContextSize(20_000, defaults: defaults)
        // 生效来源取决于本机 PCC 可用性（模拟器上通常不可用 → 自有端点预算）。
        let pccEffective = AIProviderSettings.isPCCSupportedOS && PCCAvailabilityProbe.currentUnavailableReason() == nil
        let expected = pccEffective ? 20_000 - AIProviderSettings.pccOutputReserve : 128_000
        #expect(AISettings.loadMaxContextTokens(defaults: defaults) == expected)
        // 保存值不因不可用而被改写。
        #expect(AIProviderSettings.load(defaults: defaults) == .applePrivateCloudCompute)
    }

    @Test("生效来源：PCC 不可用或系统不支持时为自有端点")
    func effectiveProvider() {
        let pcc = AIProviderKind.applePrivateCloudCompute
        #expect(AIProviderSettings.effectiveProvider(saved: pcc, isPCCSupportedOS: true, pccUnavailableReason: nil) == pcc)
        #expect(AIProviderSettings.effectiveProvider(saved: pcc, isPCCSupportedOS: true, pccUnavailableReason: .deviceNotEligible) == .customEndpoint)
        #expect(AIProviderSettings.effectiveProvider(saved: pcc, isPCCSupportedOS: true, pccUnavailableReason: .systemNotReady) == .customEndpoint)
        #expect(AIProviderSettings.effectiveProvider(saved: pcc, isPCCSupportedOS: false, pccUnavailableReason: nil) == .customEndpoint)
        #expect(AIProviderSettings.effectiveProvider(saved: .customEndpoint, isPCCSupportedOS: true, pccUnavailableReason: nil) == .customEndpoint)
    }

    @Test("不可用原因有简短的本地化文案")
    func shortReasons() {
        let reasons: [PCCFailure] = [
            .deviceNotEligible, .systemNotReady, .quotaLimitReached(resetDate: nil), .rateLimited(resetDate: nil),
            .networkFailure, .serviceUnavailable, .timeout, .unusableReply,
        ]
        for reason in reasons { #expect(!reason.shortReason.isEmpty) }
        #expect(PCCFailure.deviceNotEligible.shortReason != PCCFailure.systemNotReady.shortReason)
    }

    @Test("自有端点三要素齐全才视为已配置")
    func customEndpointConfigured() {
        var settings = AISettings(apiKey: "k", endpointURL: "https://x", modelName: "m", maxContextTokensK: 128, apiFormat: .openAI, permissionLevel: .standard)
        #expect(settings.hasCustomEndpointConfigured)
        settings.modelName = "  "
        #expect(!settings.hasCustomEndpointConfigured)
        settings.modelName = "m"
        settings.endpointURL = " "
        #expect(!settings.hasCustomEndpointConfigured)
        settings.endpointURL = "https://x"
        settings.apiKey = ""
        #expect(!settings.hasCustomEndpointConfigured)
    }
}

// MARK: - 失败以后怎么办

@Suite("PCCRecovery")
struct PCCRecoveryTests {
    private static let transient: [(PCCFailure, retries: Int)] = [
        (.networkFailure, 5), (.serviceUnavailable, 3), (.rateLimited(resetDate: nil), 3), (.timeout, 2), (.unusableReply, 2),
    ]
    private static let permanent: [PCCFailure] = [.deviceNotEligible, .systemNotReady, .quotaLimitReached(resetDate: nil)]

    /// 每次都同样失败时，先重试几次，最后怎么办。
    private func outcome(
        _ error: any Error, hadOutput: Bool = false, hasCustomEndpoint: Bool
    ) -> (retries: Int, end: PCCRecovery.Step) {
        var recovery = PCCRecovery(policy: RetryPolicy())
        var retries = 0
        while true {
            let step = recovery.nextStep(after: error, hadOutput: hadOutput, customEndpointConfigured: hasCustomEndpoint)
            guard case .retry = step else { return (retries, step) }
            retries += 1
        }
    }

    @Test("没有自有端点：暂时的故障重试几次，重试没用的直接报错")
    func withoutCustomEndpoint() {
        for (failure, retries) in Self.transient {
            #expect(outcome(PCCServiceError(failure: failure), hasCustomEndpoint: false) == (retries, .giveUp), "\(failure)")
        }
        for failure in Self.permanent {
            #expect(outcome(PCCServiceError(failure: failure), hasCustomEndpoint: false) == (0, .giveUp), "\(failure)")
        }
    }

    @Test("有自有端点、还没有输出：不等，直接换。服务正常只是回复没法用时不换")
    func withCustomEndpoint() {
        for failure in Self.transient.map(\.0) + Self.permanent where failure != .unusableReply {
            #expect(outcome(PCCServiceError(failure: failure), hasCustomEndpoint: true) == (0, .useCustomEndpoint), "\(failure)")
        }
        #expect(outcome(PCCServiceError(failure: .unusableReply), hasCustomEndpoint: true) == (2, .giveUp))
    }

    @Test("回复到一半断开：先重试，重试用完了再换")
    func afterOutput() {
        let broken = PCCServiceError(failure: .networkFailure)
        #expect(outcome(broken, hadOutput: true, hasCustomEndpoint: true) == (2, .useCustomEndpoint))
        #expect(outcome(broken, hadOutput: true, hasCustomEndpoint: false) == (2, .giveUp))
        let usedUp = PCCServiceError(failure: .quotaLimitReached(resetDate: nil))
        #expect(outcome(usedUp, hadOutput: true, hasCustomEndpoint: true) == (0, .useCustomEndpoint))
    }

    @Test("其他错误（内容拦截、上下文超限）不重试，也不换")
    func otherErrors() {
        for error in [AIServiceError.invalidResponse, .apiError(statusCode: 413, message: "too long")] {
            #expect(outcome(error, hasCustomEndpoint: true) == (0, .giveUp))
        }
    }

    @Test("限流时等到系统给出的恢复时间；要等太久就不等")
    func waitsForResetDate() throws {
        func step(resetIn seconds: TimeInterval) -> PCCRecovery.Step {
            var recovery = PCCRecovery(policy: RetryPolicy())
            let limited = PCCServiceError(failure: .rateLimited(resetDate: Date(timeIntervalSinceNow: seconds)))
            return recovery.nextStep(after: limited, hadOutput: false, customEndpointConfigured: false)
        }
        guard case .retry(let delay) = step(resetIn: 20) else { Issue.record("应当重试"); return }
        #expect((19...20).contains(delay))
        #expect(step(resetIn: 60) == .giveUp)
        guard case .retry(let short) = step(resetIn: -60) else { Issue.record("应当重试"); return }
        #expect((1...1.25).contains(short))
    }
}

@Suite("PCCServiceError")
struct PCCServiceErrorTests {
    @Test("额度错误文案包含重置时间")
    func quotaMessageIncludesResetDate() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let message = PCCServiceError(failure: .quotaLimitReached(resetDate: date)).errorDescription ?? ""
        #expect(message.contains(PCCServiceError.formatResetDate(date)))
    }
}

// MARK: - 路由

@Suite("RoutingAIService")
struct RoutingAIServiceTests {
    /// 两种流式请求：用户的消息，和执行完工具以后的结果。
    enum Request: CaseIterable {
        case message, toolResult

        func send(to service: RoutingAIService) -> AsyncStream<StreamingDelta> {
            switch self {
            case .message:
                service.sendMessageStreaming("hi", conversationHistory: [], serverContext: "", serverID: nil, permissionLevel: .standard, serverName: "s", serverCapabilities: .unknown)
            case .toolResult:
                service.sendToolResultStreaming("50%", forToolCall: TestFixtures.makeToolCall(), conversationHistory: [], serverContext: "", serverID: nil, permissionLevel: .standard, serverName: "s", serverCapabilities: .unknown)
            }
        }
    }

    /// 和任务里一样，经过 `withToolRegistry` 得到。各种故障的重试次数和默认的不同，能看出规则有没有带过去。
    private func makeService(
        custom: StubAIService,
        pcc: StubAIService,
        isPCCSelected: Bool = true,
        hasCustomEndpoint: Bool,
        busy: [TimeInterval] = [0, 0]
    ) -> RoutingAIService {
        RoutingAIService(
            custom: custom,
            pcc: pcc,
            isPCCSelected: { isPCCSelected },
            isCustomEndpointConfigured: { hasCustomEndpoint },
            retryPolicy: RetryPolicy(busy: busy, offline: [0, 0], incomplete: [0, 0]),
            backgroundPolicy: RetryPolicy(busy: [0], offline: [0, 0], incomplete: [])
        ).withToolRegistry(MockToolRegistry(), trustedInstructions: nil)
    }

    private nonisolated static let offline = StreamingDelta.error(PCCServiceError(failure: .networkFailure))
    private nonisolated static let busy = StreamingDelta.error(PCCServiceError(failure: .serviceUnavailable))

    @Test("未选用 PCC 时直接走自有端点", arguments: Request.allCases)
    func usesCustomWhenNotSelected(request: Request) async throws {
        let custom = StubAIService(deltas: [.content("custom"), .done], simpleResults: .success("custom"))
        let pcc = StubAIService(deltas: [.content("pcc"), .done], simpleResults: .success("pcc"))
        let service = makeService(custom: custom, pcc: pcc, isPCCSelected: false, hasCustomEndpoint: true)
        #expect(await received(from: request.send(to: service)) == ["custom", "done"])
        #expect(try await service.sendSimpleMessage("x", maxTokens: 500) == "custom")
        #expect(pcc.streamCalls == 0)
        #expect(pcc.simpleLimits.isEmpty)
    }

    @Test("PCC 首个事件即失败时马上改用自有端点", arguments: Request.allCases)
    func fallsBackBeforeOutput(request: Request) async {
        let custom = StubAIService(deltas: [.content("custom"), .done])
        let pcc = StubAIService(deltas: [Self.offline])
        let service = makeService(custom: custom, pcc: pcc, hasCustomEndpoint: true)
        #expect(await received(from: request.send(to: service)) == ["custom", "done"])
        #expect(pcc.streamCalls == 1)
    }

    @Test("没有自有端点时自动重试，一直不恢复才报错", arguments: Request.allCases)
    func retriesWithoutCustom(request: Request) async {
        let custom = StubAIService(deltas: [.content("custom")])
        let recovering = StubAIService(deltas: [Self.offline], [Self.busy], [.content("pcc"), .done])
        #expect(await received(from: request.send(to: makeService(custom: custom, pcc: recovering, hasCustomEndpoint: false)))
            == ["retrying", "retrying", "pcc", "done"])

        let broken = StubAIService(deltas: [Self.busy])
        #expect(await received(from: request.send(to: makeService(custom: custom, pcc: broken, hasCustomEndpoint: false)))
            == ["retrying", "retrying", "error: serviceUnavailable"])
        #expect(broken.streamCalls == 3)
        #expect(custom.streamCalls == 0)
    }

    @Test("回复到一半断开：之前的部分作废，从头重试；还是不行才改用自有端点", arguments: Request.allCases)
    func retriesAfterOutput(request: Request) async {
        let half: [StreamingDelta] = [.reasoning("Hm"), .content("Hel"), Self.offline]
        let custom = StubAIService(deltas: [.content("custom"), .done])

        let recovering = StubAIService(deltas: half, [.content("Hello"), .done])
        #expect(await received(from: request.send(to: makeService(custom: custom, pcc: recovering, hasCustomEndpoint: true)))
            == ["Hm", "Hel", "retrying", "Hello", "done"])
        #expect(custom.streamCalls == 0)

        let gone = StubAIService(deltas: half, [Self.offline])
        #expect(await received(from: request.send(to: makeService(custom: custom, pcc: gone, hasCustomEndpoint: true)))
            == ["Hm", "Hel", "retrying", "custom", "done"])

        let broken = StubAIService(deltas: half)
        #expect(await received(from: request.send(to: makeService(custom: custom, pcc: broken, hasCustomEndpoint: true)))
            == ["Hm", "Hel", "retrying", "Hm", "Hel", "retrying", "Hm", "Hel", "retrying", "custom", "done"])
    }

    @Test("等待重试时停止，就不再请求")
    func stopsWhileWaiting() async throws {
        let pcc = StubAIService(deltas: [Self.busy])
        let service = makeService(custom: StubAIService(), pcc: pcc, hasCustomEndpoint: false, busy: [1])
        for await delta in Request.message.send(to: service) {
            if case .retrying = delta { break }
        }
        try await Task.sleep(for: .seconds(1.5))
        #expect(pcc.streamCalls == 1)
    }

    @Test("非流式请求：有自有端点就改用它，没有就重试")
    func simpleMessage() async throws {
        let offline = Result<String, Error>.failure(PCCServiceError(failure: .networkFailure))
        let custom = StubAIService(simpleResults: .success("custom"))
        let failing = StubAIService(simpleResults: offline)
        #expect(try await makeService(custom: custom, pcc: failing, hasCustomEndpoint: true).sendSimpleMessage("x", maxTokens: 500) == "custom")
        #expect(failing.simpleLimits == [500])
        #expect(custom.simpleLimits == [500])

        let recovering = StubAIService(simpleResults: offline, .success("pcc"))
        #expect(try await makeService(custom: custom, pcc: recovering, hasCustomEndpoint: false).sendSimpleMessage("x", maxTokens: 500) == "pcc")
        #expect(recovering.simpleLimits == [500, 500])

        let broken = StubAIService(simpleResults: offline)
        await #expect(throws: PCCServiceError(failure: .networkFailure)) {
            try await makeService(custom: custom, pcc: broken, hasCustomEndpoint: false).sendSimpleMessage("x", maxTokens: 500)
        }
        #expect(broken.simpleLimits.count == 3)
        #expect(custom.simpleLimits.count == 1)
    }

    @Test("任务的工具（含记忆工具）同时交给 PCC 和自有端点")
    @MainActor
    func passesTaskToolsToBothServices() throws {
        let custom = StubAIService()
        let pcc = StubAIService()
        let service = makeService(custom: custom, pcc: pcc, hasCustomEndpoint: true)
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let factory = TaskExecutionContextFactory(
            sshManager: SSHSessionManager(),
            toolRegistry: ToolRegistry(tools: [ReadFileTool()]),
            memoryService: MemoryService(store: store, aiService: service),
            store: store
        )
        _ = factory.makeTaskTools(serverID: UUID(), aiService: service)
        #expect(pcc.toolNames == ["read_file", "memory_write"])
        #expect(custom.toolNames == ["read_file", "memory_write"])
    }
}
