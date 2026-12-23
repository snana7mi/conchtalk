/// 文件说明：ToolSafetyGate，工具安全分级校验与权限映射后决定执行/确认/禁止。
import Foundation

/// ToolGateResult：安全门评估结果。
nonisolated enum ToolGateResult: Sendable {
    /// 工具已成功执行，附带结果和是否为写操作标记。
    case executed(ToolExecutionResult, hadWrite: Bool)
    /// 工具执行过程中抛出异常。
    case executionError(String, ToolOutcome)
    /// 用户拒绝了需要确认的操作。
    case denied
    /// 需要确认，但一直没有人回应。
    case unanswered
    /// 操作被安全策略禁止。
    case forbidden
}

/// ToolSafetyGate：
/// 工具安全分级校验 + permission level 映射 + 执行。
/// 职责单一：只负责"能不能执行"的决策与执行，不涉及消息构建和后续 AI 交互。
nonisolated enum ToolSafetyGate {

    /// 评估工具安全级别并执行（或拒绝/禁止）。
    /// - Parameters:
    ///   - toolCall: AI 发起的工具调用。
    ///   - tool: 对应的工具实例。
    ///   - arguments: 解码后的调用参数。
    ///   - sshClient: SSH 客户端，供工具执行远端命令。
    ///   - permissionLevel: 当前生效的权限等级。
    ///   - serverID: 当前服务器 ID（供授权策略按服务器查询/记忆；nil 时不查规则、不记忆）。
    ///   - policyStore: 授权策略协作者（自动放行查询 / 建议规则 / 持久化 / 会话信任）。
    ///   - previewBuilder: 写操作预览协作者（确认前构建 Diff/影响预览）。
    ///   - onConfirmation: 需要用户确认时的回调（携带预览 + 建议规则的请求）。
    ///   - onStart: 已经放行，马上开始执行。
    ///   - onOutput: 工具实时输出回调（累积文本）。
    ///   - onAgentEvents: ACP 编码代理流式事件批量回调。
    /// - Returns: 安全门评估结果。
    static func evaluate(
        toolCall: ToolCall,
        tool: ToolProtocol,
        arguments: [String: Any],
        sshClient: SSHClientProtocol,
        permissionLevel: PermissionLevel,
        serverID: UUID? = nil,
        policyStore: ApprovalPolicyProviding = NoOpApprovalPolicy(),
        previewBuilder: ApprovalPreviewProviding = ApprovalPreviewBuilder(),
        onConfirmation: @Sendable (ConfirmationRequest) async -> CommandApproval,
        onStart: @MainActor @Sendable () -> Void = {},
        onOutput: @MainActor @escaping @Sendable (String) -> Void,
        onAgentEvents: @MainActor @escaping @Sendable ([AgentStreamEvent]) -> Void
    ) async -> ToolGateResult {
        let rawSafety = tool.validateSafety(arguments: arguments)
        let policyAdjusted = await Self.adjustForCommandPolicy(
            rawSafety,
            toolName: tool.name,
            arguments: arguments,
            serverID: serverID,
            policyStore: policyStore
        )
        // 允许列表可以跳过命令本身的确认，但不能把后台启动降成自动执行。
        // 后台模式会留下进程和日志；禁止与拒绝列表的结果保持不变。
        let safetyAfterPolicy = keepBackgroundConfirmation(
            policyAdjusted,
            toolName: tool.name,
            arguments: arguments
        )
        let effectiveSafety = permissionLevel.effectiveSafetyLevel(safetyAfterPolicy)
        // 写操作属性来自工具原始分级，不应被 strict/permissive 或允许列表的审批映射改变。
        let hadWrite = rawSafety == .needsConfirmation

        switch effectiveSafety {
        case .safe:
            await onStart()
            return await run(
                tool: tool, arguments: arguments, sshClient: sshClient, hadWrite: hadWrite,
                onOutput: onOutput, onAgentEvents: onAgentEvents
            )

        case .needsConfirmation:
            var approved = false
            if let serverID,
               await policyStore.autoApproves(serverID: serverID, toolName: tool.name,
                                              arguments: arguments, permissionLevel: permissionLevel) {
                approved = true
            }
            if !approved {
                let preview = await previewBuilder.buildPreview(toolName: tool.name, arguments: arguments, sshClient: sshClient)
                var suggested: ApprovalRule? = nil
                if let serverID {
                    suggested = await policyStore.suggestRule(serverID: serverID, toolName: tool.name,
                                                              arguments: arguments, permissionLevel: permissionLevel)
                }
                let request = ConfirmationRequest(toolCall: toolCall, preview: preview,
                                                  suggestedRule: suggested, canRemember: suggested != nil)
                switch await onConfirmation(request) {
                case .denied:
                    return .denied
                case .expired:
                    return .unanswered
                case .approvedOnce:
                    break
                case .approvedForSession:
                    if let serverID, let m = suggested?.matcher {
                        await policyStore.trustForSession(serverID: serverID, matcher: m)
                    }
                case .approvedAlways(let rule):
                    await policyStore.save(rule)
                }
            }
            await onStart()
            return await run(
                tool: tool, arguments: arguments, sshClient: sshClient, hadWrite: hadWrite,
                onOutput: onOutput, onAgentEvents: onAgentEvents
            )

        case .forbidden:
            return .forbidden
        }
    }

    /// 执行已经放行的工具，把异常转成模型看得懂的错误文本。
    private static func run(
        tool: ToolProtocol,
        arguments: [String: Any],
        sshClient: SSHClientProtocol,
        hadWrite: Bool,
        onOutput: @MainActor @escaping @Sendable (String) -> Void,
        onAgentEvents: @MainActor @escaping @Sendable ([AgentStreamEvent]) -> Void
    ) async -> ToolGateResult {
        let start = ContinuousClock.now
        do {
            let result = try await StreamingToolExecutor.execute(
                tool: tool, arguments: arguments, sshClient: sshClient,
                onOutput: onOutput, onAgentEvents: onAgentEvents
            )
            return .executed(result, hadWrite: hadWrite)
        } catch {
            let status: ToolOutcome.Status = switch error {
            case is CancellationError: .cancelled
            case SSHError.timeout: .timedOut
            default: .failed
            }
            return .executionError(
                "ERROR: " + modelDescription(of: error),
                ToolOutcome(status: status, duration: start.duration(to: .now).seconds)
            )
        }
    }

    /// 给模型看的错误说明。`SSHError` 的文案是给用户看的，会跟着界面语言变，也没有说清命令到底有没有发出去。
    private static func modelDescription(of error: any Error) -> String {
        switch error {
        case SSHError.notConnected:
            "Not connected to the server, so nothing was run."
        case SSHError.connectionFailed(let reason):
            "Could not connect to the server, so nothing was run: \(reason)"
        case SSHError.commandFailed(let reason):
            reason
        case SSHError.noSuchFile(let path):
            "No such file: \(path)"
        case SSHError.timeout:
            "No result within the time limit. It may have partly run, so check the current state before running it again."
        default:
            error.localizedDescription
        }
    }

    /// 只对 `execute_ssh_command` 叠加服务器词表。拒绝与内置禁止优先；允许列表不能放行禁止命令。
    private static func adjustForCommandPolicy(
        _ raw: SafetyLevel,
        toolName: String,
        arguments: [String: Any],
        serverID: UUID?,
        policyStore: ApprovalPolicyProviding
    ) async -> SafetyLevel {
        guard toolName == "execute_ssh_command",
              let serverID,
              let command = arguments["command"] as? String else {
            return raw
        }
        let policy = await policyStore.commandPolicy(for: serverID)
        return CommandHardening.applying(policy, to: raw, command: command)
    }

    /// `background: true` 在允许列表命中后仍需要确认。禁止和拒绝不受影响。
    private static func keepBackgroundConfirmation(
        _ adjusted: SafetyLevel,
        toolName: String,
        arguments: [String: Any]
    ) -> SafetyLevel {
        guard toolName == "execute_ssh_command",
              adjusted == .safe,
              ToolArguments.bool(arguments["background"]) else {
            return adjusted
        }
        return .needsConfirmation
    }
}
