/// 文件说明：SubagentRunner，复用 ExecuteNaturalLanguageCommandUseCase 跑子 agent，含并发限流与受限工具表。
import Foundation

/// SubagentRunner：
/// 为每个任务实例化一个受限的子 ExecuteNaturalLanguageCommandUseCase 并运行，
/// 并发上限内并行；确认请求经 SubagentApprovalGate 串行冒泡到父回调。
/// - 失败隔离：单个子 agent 抛错只影响其自身结果（succeeded=false），不会中断其余任务。
/// - 嵌套防护：受限工具表永远剔除 `dispatch_subagent`，子 agent 无法再派生子 agent。
nonisolated final class SubagentRunner: SubagentRunning, @unchecked Sendable {
    private let aiService: AIServiceProtocol
    private let sshClient: SSHClientProtocol
    private let baseToolRegistry: ToolRegistryProtocol
    private let registry: SubagentRegistry
    private let serverID: UUID?
    private let permissionLevel: PermissionLevel
    private let serverContext: String
    private let approvalGate: SubagentApprovalGate
    private let parentConfirm: @Sendable (ConfirmationRequest) async -> CommandApproval
    /// 授权策略协作者（透传给子 UseCase，使子 agent 与主循环共用同一规则/会话信任）。
    private let approvalPolicyStore: ApprovalPolicyProviding
    /// 写操作预览协作者（透传给子 UseCase）。
    private let approvalPreviewBuilder: ApprovalPreviewProviding
    /// 同时运行的子 agent 上限（至少 1）。
    private let maxConcurrent: Int
    /// 子循环的最大迭代轮数（比主循环更小，更快收敛）。
    private let subMaxIterations: Int
    /// 模型上下文窗口可用的 token 数。
    private let maxContextTokens: Int

    /// 初始化编排器并注入子循环所需依赖。
    /// - Parameters:
    ///   - aiService: 与主 UseCase 共用的 AI 服务。
    ///   - sshClient: 与主 UseCase 共用的 SSH 客户端。
    ///   - baseToolRegistry: 父级工具表，受限工具表在其基础上按白名单裁剪。
    ///   - registry: subagent 角色注册表，用于按名查找角色定义。
    ///   - serverID: 当前服务器 ID（透传给子 UseCase）。
    ///   - permissionLevel: 生效的操作权限等级（透传给子 UseCase）。
    ///   - serverContext: 服务器上下文，会与角色 systemPrompt 拼接注入子 UseCase。
    ///   - approvalGate: 确认串行闸，保证并行子 agent 的确认请求一次只冒泡一个。
    ///   - parentConfirm: 父级确认入口，复用主循环的审批通道。
    ///   - maxConcurrent: 并发上限（默认 2，内部夹紧到至少 1）。
    ///   - subMaxIterations: 子循环最大轮数（默认 12）。
    ///   - maxContextTokens: 模型上下文窗口可用的 token 数，与主循环相同。
    init(
        aiService: AIServiceProtocol,
        sshClient: SSHClientProtocol,
        baseToolRegistry: ToolRegistryProtocol,
        registry: SubagentRegistry,
        serverID: UUID?,
        permissionLevel: PermissionLevel,
        serverContext: String,
        approvalGate: SubagentApprovalGate,
        parentConfirm: @escaping @Sendable (ConfirmationRequest) async -> CommandApproval,
        approvalPolicyStore: ApprovalPolicyProviding = NoOpApprovalPolicy(),
        approvalPreviewBuilder: ApprovalPreviewProviding = ApprovalPreviewBuilder(),
        maxConcurrent: Int = BoundedParallelMap.defaultMaxConcurrent,
        subMaxIterations: Int = 12,
        maxContextTokens: Int = 100_000
    ) {
        self.aiService = aiService
        self.sshClient = sshClient
        self.baseToolRegistry = baseToolRegistry
        self.registry = registry
        self.serverID = serverID
        self.permissionLevel = permissionLevel
        self.serverContext = serverContext
        self.approvalGate = approvalGate
        self.parentConfirm = parentConfirm
        self.approvalPolicyStore = approvalPolicyStore
        self.approvalPreviewBuilder = approvalPreviewBuilder
        self.maxConcurrent = max(1, maxConcurrent)
        self.subMaxIterations = subMaxIterations
        self.maxContextTokens = maxContextTokens
    }

    /// 并发执行任务并按输入顺序回填结果。
    /// 限流、取消后不再补投、失败隔离都交给 `BoundedParallelMap`，与跨服务器批处理共用同一策略。
    func run(tasks: [SubagentTask]) async -> [SubagentResult] {
        await BoundedParallelMap.map(tasks, maxConcurrent: maxConcurrent) { task in
            await self.runOne(task)
        }
    }

    /// 执行单个任务：查角色 → 建受限工具表 → 跑子 UseCase → 取最终结论。
    /// 找不到角色时返回失败结果（不抛错），保证失败隔离。
    private func runOne(_ task: SubagentTask) async -> SubagentResult {
        guard let def = registry.subagent(named: task.subagentType) else {
            return SubagentResult(
                subagentName: task.subagentType,
                task: task.prompt,
                outcome: "",
                succeeded: false,
                errorSummary: "Unknown subagent type: \(task.subagentType)"
            )
        }

        let restricted = makeRestrictedRegistry(for: def)
        let scopedAIService: AIServiceProtocol
        let scopedPrompt: String
        if let scopableAIService = aiService as? any ToolScopableAIService {
            scopedAIService = scopableAIService.withToolRegistry(
                restricted,
                trustedInstructions: def.systemPrompt
            )
            scopedPrompt = task.prompt
        } else {
            scopedAIService = aiService
            // 测试替身等通用 AIService 无法注入 system 区域，保留角色语义作为回退。
            scopedPrompt = """
            App-provided subagent role:
            \(def.systemPrompt)

            Task:
            \(task.prompt)
            """
        }
        let sub = ExecuteNaturalLanguageCommandUseCase(
            aiService: scopedAIService,
            sshClient: sshClient,
            toolRegistry: restricted,
            serverID: serverID,
            permissionLevel: permissionLevel,
            maxIterations: subMaxIterations,
            approvalPolicyStore: approvalPolicyStore,
            approvalPreviewBuilder: approvalPreviewBuilder
        )
        // 窗口小的模型读几段大输出就满了，和主循环一样压缩。这里没有用户说的话，不用来整理记忆。
        sub.maxContextTokens = maxContextTokens
        sub.contextCompactor = ContextCompactor(aiService: aiService, memoryService: nil)
        // 确认请求经串行闸冒泡到父回调，避免并行子 agent 的确认互相覆盖。
        sub.onToolCallNeedsConfirmation = { [approvalGate, parentConfirm] request in
            await approvalGate.requestConfirmation(request, via: parentConfirm)
        }

        do {
            let messages = try await sub.execute(
                userMessage: scopedPrompt,
                conversationHistory: [],
                serverContext: serverContext
            )
            // 中途说的话也是 assistant 消息，只有最后一条才是结论
            let conclusion = messages.last.flatMap { $0.role == .assistant ? $0.content : nil }
            return SubagentResult(
                subagentName: def.name,
                task: task.prompt,
                outcome: conclusion ?? "",
                succeeded: conclusion != nil,
                errorSummary: conclusion == nil ? "Stopped before reaching a conclusion." : nil
            )
        } catch {
            return SubagentResult(
                subagentName: def.name,
                task: task.prompt,
                outcome: "",
                succeeded: false,
                errorSummary: "\(error)"
            )
        }
    }

    /// 只属于主 agentic loop 的工具：子 agent 不能再派生子 agent，也不能直接向用户提问、更新用户可见的计划或改动记忆。
    nonisolated static let mainLoopOnlyTools: Set<String> = [
        DispatchSubagentTool.toolName,
        AskUserTool.toolName,
        UpdatePlanTool.toolName,
        MemoryWriteTool.toolName,
    ]

    /// 构建受限工具注册表：按白名单过滤；空白名单继承父工具；永远剔除主循环专属工具（嵌套防护 / 用户交互）。
    /// - Note: 设为 internal（非 private）以便单测直接验证裁剪结果。
    func makeRestrictedRegistry(for def: SubagentDefinition) -> ToolRegistry {
        let parentTools = baseToolRegistry.tools.filter { !Self.mainLoopOnlyTools.contains($0.name) }
        if def.allowedTools.isEmpty {
            return ToolRegistry(tools: parentTools)
        }
        let allow = Set(def.allowedTools)
        return ToolRegistry(tools: parentTools.filter { allow.contains($0.name) })
    }
}
