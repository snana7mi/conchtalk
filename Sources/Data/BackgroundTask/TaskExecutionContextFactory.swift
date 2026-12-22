/// 文件说明：TaskExecutionContextFactory，封装任务执行所需的上下文构建与工具注册表组装。
import Foundation

/// TaskExecutionContextFactory：
/// 封装服务器上下文构建、工具注册表组装、权限解析逻辑，
/// 供 TaskExecutionCoordinator 使用。
@MainActor
struct TaskExecutionContextFactory {

    // MARK: - Dependencies

    private let sshManager: SSHSessionManager
    private let toolRegistry: ToolRegistryProtocol
    private let memoryContextProvider: MemoryContextProvider
    private let memoryService: MemoryService?
    private let store: SwiftDataStore

    /// 授权策略协作者（传递给任务级 ExecuteNaturalLanguageCommandUseCase / SubagentRunner）。
    let approvalPolicyStore: ApprovalPolicyProviding
    /// 写操作预览协作者（同上）。
    let approvalPreviewBuilder: ApprovalPreviewProviding

    init(
        sshManager: SSHSessionManager,
        toolRegistry: ToolRegistryProtocol,
        memoryContextProvider: MemoryContextProvider,
        memoryService: MemoryService?,
        store: SwiftDataStore,
        approvalPolicyStore: ApprovalPolicyProviding = NoOpApprovalPolicy(),
        approvalPreviewBuilder: ApprovalPreviewProviding = ApprovalPreviewBuilder()
    ) {
        self.sshManager = sshManager
        self.toolRegistry = toolRegistry
        self.memoryContextProvider = memoryContextProvider
        self.memoryService = memoryService
        self.store = store
        self.approvalPolicyStore = approvalPolicyStore
        self.approvalPreviewBuilder = approvalPreviewBuilder
    }

    /// 任务执行用的 SSH 客户端。执行途中断线重连后会自动换用新连接。
    func getClient(for serverID: UUID) -> (any SSHClientProtocol)? {
        guard sshManager.hasClientOrIsReconnecting(for: serverID) else { return nil }
        return ReconnectingSSHClient(manager: sshManager, serverID: serverID)
    }

    // MARK: - Context Construction

    /// 构建服务器上下文字符串，包含基础信息、系统 profile、服务器 AGENTS.md / skills 摘要和记忆上下文。
    func buildServerContext(serverID: UUID, server: Server, userInput: String) async -> String {
        let detectedOS = sshManager.getDetectedOS(for: serverID)
        var baseServerContext = "ServerName: \(server.name), Host: \(server.host), User: \(server.username), OS: \(detectedOS)"

        // 系统 profile
        let profile = try? await store.fetchSystemProfile(forServer: serverID)
        if let profile {
            baseServerContext += "\n\n" + profile.formattedContext()
        }

        // 服务器 ~/AGENTS.md 与 ~/.agents/skills 摘要（只读，按连接缓存）
        if let block = await sshManager.agentInstructions(for: serverID)?.contextBlock {
            baseServerContext += "\n\n" + block
        }

        // 记忆上下文
        let memoryBlock = await memoryContextProvider.buildMemoryContext(serverID: serverID, userInput: userInput)
        return memoryBlock.isEmpty
            ? baseServerContext
            : baseServerContext + "\n\n" + memoryBlock
    }

    // MARK: - Tool Registry

    /// 构建任务级工具注册表，按需注入记忆读写工具。
    func makeTaskToolRegistry(serverID: UUID) -> ToolRegistryProtocol {
        return ToolRegistryFactory.makeTaskRegistry(
            baseTools: toolRegistry.tools,
            serverID: serverID,
            memoryService: memoryService
        )
    }

    // MARK: - Permission Resolution

    /// 解析有效权限等级（服务器级 > 全局默认）。
    nonisolated func resolvePermissionLevel(server: Server) -> PermissionLevel {
        let globalPermissionLevel = AISettings.load().permissionLevel
        return server.permissionLevel.resolved(globalLevel: globalPermissionLevel)
    }

    // MARK: - SSH Client

    /// 获取指定服务器的 SSH 客户端。
    func getSSHClient(for serverID: UUID) -> NIOSSHClient? {
        sshManager.getClient(for: serverID)
    }

    /// 获取 SSHSessionManager 引用（供任务后处理使用）。
    var sshSessionManager: SSHSessionManager { sshManager }
}
