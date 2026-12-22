/// 文件说明：SpecialToolHandlerTests，验证特殊 tool 拦截逻辑。
import Testing
@testable import ConchTalk

@Suite("SpecialToolHandler")
struct SpecialToolHandlerTests {
    private func answer(_ result: AgentConnectionResult) async -> AgentConnectionAnswer {
        let toolCall = TestFixtures.makeToolCall(toolName: "suggest_agent_connection", arguments: ["agent": "opencode"])
        return await SpecialToolHandler.handleSuggestAgentConnection(toolCall: toolCall) { _, _ in result }
    }

    @Test("用户确认接入后结束本轮")
    func agentConnectionConfirmed() async {
        #expect(await answer(.confirmed(cwd: nil)).endsRun)
    }

    @Test("取消、不支持、自定义路径都继续，并把结果告诉模型")
    func agentConnectionContinues() async {
        let cancelled = await answer(.cancelled)
        #expect(!cancelled.endsRun && cancelled.output.contains("cancelled"))
        let unsupported = await answer(.unsupported)
        #expect(!unsupported.endsRun && unsupported.output.contains("ACP protocol"))
        let customPath = await answer(.customPath)
        #expect(!customPath.endsRun && customPath.output.contains("custom working directory"))
    }

    @Test("参数正确传递给回调；空目录当作没有给")
    func agentConnectionParametersPassed() async {
        let received = LockedBox<[String?]>([])
        for cwd in ["/home/user/project", ""] {
            let toolCall = TestFixtures.makeToolCall(
                toolName: "suggest_agent_connection", arguments: ["agent": "opencode", "cwd": cwd]
            )
            _ = await SpecialToolHandler.handleSuggestAgentConnection(toolCall: toolCall) { agent, cwd in
                received.withValue { $0 += [agent, cwd] }
                return .cancelled
            }
        }
        #expect(received.value == ["opencode", "/home/user/project", "opencode", nil])
    }

    @Test("工具说明只提到确实存在的工具")
    func descriptionMentionsRealTools() {
        let tool = SuggestAgentConnectionTool()
        let properties = tool.parametersSchema["properties"] as? [String: Any]
        #expect(properties?.keys.sorted() == ["agent", "cwd", "reason"])
        #expect(!tool.description.contains("list_directory"))
        #expect(!tool.description.contains("refresh_capabilities"))
    }
}
