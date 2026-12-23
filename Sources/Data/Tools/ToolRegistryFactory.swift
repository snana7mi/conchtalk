/// 文件说明：ToolRegistryFactory，统一构建基础工具与任务级工具注册表。
import Foundation

/// ToolRegistryFactory：
/// 将应用启动时的基础工具注册和任务执行时的上下文工具注入收敛到同一入口，
/// 避免工具组装逻辑分散在多个模块中。
nonisolated enum ToolRegistryFactory {
    /// 构建应用级基础工具列表。
    static func makeBaseTools(
        skillRegistry: any SkillLookingUp,
        keychainService: KeychainServiceProtocol,
        subagentSummaries: String = ""
    ) -> [ToolProtocol] {
        [
            ExecuteSSHCommandTool(),
            PollBackgroundCommandTool(),
            ReadFileTool(),
            WriteFileTool(),
            EditFileTool(),
            RollbackFileTool(),
            GlobTool(),
            GrepTool(),
            UploadFileTool(),
            WebSearchTool(keychainService: keychainService),
            WebFetchTool(),
            SuggestAgentConnectionTool(),
            ActivateSkillTool(skillRegistry: skillRegistry),
            DispatchSubagentTool(subagentSummaries: subagentSummaries),
            UpdatePlanTool(),
            AskUserTool(),
        ]
    }

    /// 基于基础工具构建应用级注册表。
    static func makeBaseRegistry(
        skillRegistry: any SkillLookingUp,
        keychainService: KeychainServiceProtocol,
        subagentSummaries: String = ""
    ) -> ToolRegistry {
        ToolRegistry(tools: makeBaseTools(
            skillRegistry: skillRegistry,
            keychainService: keychainService,
            subagentSummaries: subagentSummaries
        ))
    }

    /// 构建任务级注册表：基础工具，加上当前服务器的记忆工具。
    static func makeTaskRegistry(
        baseTools: [ToolProtocol],
        serverID: UUID,
        memoryService: MemoryService?
    ) -> ToolRegistry {
        guard let memoryService else { return ToolRegistry(tools: baseTools) }
        return ToolRegistry(tools: baseTools + [MemoryWriteTool(serverID: serverID, memoryService: memoryService)])
    }
}
