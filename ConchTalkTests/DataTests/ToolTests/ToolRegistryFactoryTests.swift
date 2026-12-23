/// 文件说明：ToolRegistryFactoryTests，验证基础工具与任务级工具注册的一致性。
import Testing
@testable import ConchTalk
import Foundation

@Suite("ToolRegistryFactory")
struct ToolRegistryFactoryTests {
    @Test("记忆工具只在有服务器的任务里提供")
    @MainActor
    func taskRegistryAddsMemoryTool() throws {
        let baseTools: [any ToolProtocol] = [ReadFileTool(), WriteFileTool()]
        let memoryService = MemoryService(store: try ChatViewModelTestSupport.makeInMemoryStore(), aiService: MockAIService())

        let withoutMemory = ToolRegistryFactory.makeTaskRegistry(baseTools: baseTools, serverID: UUID(), memoryService: nil)
        #expect(withoutMemory.tools.map(\.name) == ["read_file", "write_file"])
        let withMemory = ToolRegistryFactory.makeTaskRegistry(baseTools: baseTools, serverID: UUID(), memoryService: memoryService)
        #expect(withMemory.tools.map(\.name) == ["read_file", "write_file", "memory_write"])
    }

    @Test("base tools 注册用户自有 Brave web_search")
    func baseToolsIncludeUserOwnedWebSearch() {
        let tools = ToolRegistryFactory.makeBaseTools(
            skillRegistry: SkillRegistry(preloaded: []),
            keychainService: MockKeychainService()
        )
        let hasWebSearch = tools.contains { $0.name == "web_search" }
        #expect(hasWebSearch)
    }
}
