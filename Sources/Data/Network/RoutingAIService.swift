/// 文件说明：RoutingAIService，按用户选择在 Apple PCC 与自有端点之间路由 AI 请求，并处理 PCC 的失败。
import Foundation

/// ToolScopableAIService：可生成「指定工具表 + 可信角色说明」视图的 AI 服务（供任务与 subagent 使用）。
nonisolated protocol ToolScopableAIService: AIServiceProtocol {
    func withToolRegistry(_ toolRegistry: ToolRegistryProtocol, trustedInstructions: String?) -> Self
}

extension UserAIService: ToolScopableAIService {}

/// RoutingAIService：
/// - 每次请求时读取服务来源设置，因此在设置页保存后立即生效。
/// - 选用 PCC 且系统为 iOS 27+ 时走 `PCCAIService`；否则走 `UserAIService`。
/// - PCC 失败时按 `PCCRecovery` 重试，或者整轮改用自有端点；都不行才把本地化的错误交给界面。
///   自有端点的重试在 `AIRequestExecutor` 里。
nonisolated final class RoutingAIService: AIServiceProtocol, ToolScopableAIService, @unchecked Sendable {
    private let custom: any ToolScopableAIService
    private let pcc: (any ToolScopableAIService)?
    private let isPCCSelected: @Sendable () -> Bool
    private let isCustomEndpointConfigured: @Sendable () -> Bool
    private let retryPolicy: RetryPolicy
    private let backgroundPolicy: RetryPolicy

    init(
        custom: any ToolScopableAIService,
        pcc: (any ToolScopableAIService)?,
        isPCCSelected: @escaping @Sendable () -> Bool,
        isCustomEndpointConfigured: @escaping @Sendable () -> Bool,
        retryPolicy: RetryPolicy = RetryPolicy(),
        backgroundPolicy: RetryPolicy = .background
    ) {
        self.custom = custom
        self.pcc = pcc
        self.isPCCSelected = isPCCSelected
        self.isCustomEndpointConfigured = isCustomEndpointConfigured
        self.retryPolicy = retryPolicy
        self.backgroundPolicy = backgroundPolicy
    }

    /// 生产装配：自有端点始终可用；PCC 仅在 iOS 27+ 创建。
    convenience init(
        keychainService: KeychainServiceProtocol,
        toolRegistry: ToolRegistryProtocol,
        skillRegistry: any SkillLookingUp
    ) {
        let pcc: (any ToolScopableAIService)?
        if #available(iOS 27.0, macOS 27.0, *) {
            pcc = PCCAIService(toolRegistry: toolRegistry, skillRegistry: skillRegistry)
        } else {
            pcc = nil
        }
        self.init(
            custom: UserAIService(keychainService: keychainService, toolRegistry: toolRegistry, skillRegistry: skillRegistry),
            pcc: pcc,
            isPCCSelected: { AIProviderSettings.isPCCSelected() },
            isCustomEndpointConfigured: { AISettings.load(keychainService: keychainService).hasCustomEndpointConfigured }
        )
    }

    func withToolRegistry(_ toolRegistry: ToolRegistryProtocol, trustedInstructions: String?) -> RoutingAIService {
        RoutingAIService(
            custom: custom.withToolRegistry(toolRegistry, trustedInstructions: trustedInstructions),
            pcc: pcc?.withToolRegistry(toolRegistry, trustedInstructions: trustedInstructions),
            isPCCSelected: isPCCSelected,
            isCustomEndpointConfigured: isCustomEndpointConfigured,
            retryPolicy: retryPolicy,
            backgroundPolicy: backgroundPolicy
        )
    }

    /// 本次请求应使用的 PCC 服务；未选用或系统不支持时为 nil。
    private var activePCC: (any ToolScopableAIService)? {
        isPCCSelected() ? pcc : nil
    }

    // MARK: - Streaming

    func sendMessageStreaming(_ message: String, conversationHistory: [Message], serverContext: String, serverID: UUID?, permissionLevel: PermissionLevel, serverName: String, serverCapabilities: ServerCapabilities) -> AsyncStream<StreamingDelta> {
        route { service in
            service.sendMessageStreaming(message, conversationHistory: conversationHistory, serverContext: serverContext, serverID: serverID, permissionLevel: permissionLevel, serverName: serverName, serverCapabilities: serverCapabilities)
        }
    }

    func sendToolResultStreaming(_ result: String, forToolCall: ToolCall, conversationHistory: [Message], serverContext: String, serverID: UUID?, permissionLevel: PermissionLevel, serverName: String, serverCapabilities: ServerCapabilities) -> AsyncStream<StreamingDelta> {
        route { service in
            service.sendToolResultStreaming(result, forToolCall: forToolCall, conversationHistory: conversationHistory, serverContext: serverContext, serverID: serverID, permissionLevel: permissionLevel, serverName: serverName, serverCapabilities: serverCapabilities)
        }
    }

    private typealias StreamingRequest = @Sendable (any AIServiceProtocol) -> AsyncStream<StreamingDelta>

    private func route(_ request: @escaping StreamingRequest) -> AsyncStream<StreamingDelta> {
        guard let pcc = activePCC else { return request(custom) }
        return AsyncStream { continuation in
            let task = Task {
                await self.forward(request, from: pcc, to: continuation)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 转发 PCC 的回复，失败时重试或改用自有端点。
    private func forward(
        _ request: StreamingRequest,
        from pcc: any AIServiceProtocol,
        to continuation: AsyncStream<StreamingDelta>.Continuation
    ) async {
        var recovery = PCCRecovery(policy: retryPolicy)
        while true {
            var hadOutput = false
            var failure: (any Error)?
            for await delta in request(pcc) {
                if case .error(let error) = delta {
                    failure = error
                } else {
                    hadOutput = hadOutput || delta.isOutput
                    continuation.yield(delta)
                }
            }
            guard let failure, !Task.isCancelled else { return }
            switch nextStep(of: &recovery, after: failure, hadOutput: hadOutput) {
            case .retry(let delay):
                continuation.yield(.retrying)
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            case .useCustomEndpoint:
                // 已经输出的部分作废，免得和自有端点的回复重复
                if hadOutput { continuation.yield(.retrying) }
                for await delta in request(custom) { continuation.yield(delta) }
                return
            case .giveUp:
                continuation.yield(.error(failure))
                return
            }
        }
    }

    private func nextStep(of recovery: inout PCCRecovery, after error: any Error, hadOutput: Bool) -> PCCRecovery.Step {
        let step = recovery.nextStep(after: error, hadOutput: hadOutput, customEndpointConfigured: isCustomEndpointConfigured())
        #if DEBUG
        print("[AIRouting] PCC failed (\(error)): \(step)")
        #endif
        return step
    }

    // MARK: - Non-streaming

    func sendSimpleMessage(_ prompt: String, maxTokens: Int) async throws -> String {
        guard let pcc = activePCC else { return try await custom.sendSimpleMessage(prompt, maxTokens: maxTokens) }
        var recovery = PCCRecovery(policy: backgroundPolicy)
        while true {
            do {
                return try await pcc.sendSimpleMessage(prompt, maxTokens: maxTokens)
            } catch {
                try Task.checkCancellation()
                switch nextStep(of: &recovery, after: error, hadOutput: false) {
                case .retry(let delay): try await Task.sleep(for: .seconds(delay))
                case .useCustomEndpoint: return try await custom.sendSimpleMessage(prompt, maxTokens: maxTokens)
                case .giveUp: throw error
                }
            }
        }
    }

    func estimateRequestOverheadTokens(serverContext: String, permissionLevel: PermissionLevel, serverName: String, serverCapabilities: ServerCapabilities) -> Int {
        (activePCC ?? custom).estimateRequestOverheadTokens(
            serverContext: serverContext,
            permissionLevel: permissionLevel,
            serverName: serverName,
            serverCapabilities: serverCapabilities
        )
    }
}
