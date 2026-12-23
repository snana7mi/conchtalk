/// 文件说明：ServerCapabilitiesTests，测试 ServerCapabilities 实体的默认值与属性行为。
import Testing
@testable import ConchTalk

@Suite("ServerCapabilities Entity")
struct ServerCapabilitiesTests {

    // MARK: - unknown 默认值

    @Test("unknown：静态默认值 availableAgents 为空")
    func unknownDefault() {
        let caps = ServerCapabilities.unknown
        #expect(caps.availableAgents.isEmpty)
    }

    // MARK: - 启动命令

    @Test("启动命令和各代理的官方文档一致", arguments: [
        (AgentType.opencode, "/bin/opencode acp"),
        (.cursor, "/bin/cursor-agent acp"),
        (.githubCopilot, "/bin/copilot --acp"),
        (.vibe, "/bin/vibe-acp"),
        (.junie, "/bin/junie --acp=true"),
        (.droid, "/bin/droid exec --output-format acp"),
        (.dockerAgent, "/bin/docker-agent serve acp"),
        (.blackbox, "/bin/blackbox --experimental-acp"),
        (.grok, "/bin/grok --no-auto-update agent stdio"),
        (.antigravity, "/bin/agy acp"),
        (.kilo, "/bin/kilo acp"),
        (.amp, "/bin/amp-acp"),
        (.devin, "/bin/devin acp"),
        (.duo, "/bin/duo acp"),
        (.vtcode, "env VT_ACP_ENABLED=1 VT_ACP_ZED_ENABLED=1 /bin/vtcode acp"),
    ])
    func startCommand(type: AgentType, command: String) {
        #expect(AgentInfo(type: type, path: "/bin/\(type.binaryName)", version: nil).acpCommand == command)
    }

    // MARK: - logoAssetName

    @Test("logoAssetName 遵循 logo- 前缀命名约定")
    func logoAssetNameFollowsNamingConvention() {
        for name in AgentType.allCases.compactMap(\.logoAssetName) {
            #expect(name.hasPrefix("logo-"))
        }
    }

    // MARK: - from(displayName:)

    @Test("from(displayName:) 能正确反查每个 AgentType")
    func fromDisplayNameMatchesAll() {
        for agentType in AgentType.allCases {
            let result = AgentType.from(displayName: agentType.displayName)
            #expect(result == agentType, "from(displayName:) failed for \(agentType.displayName)")
        }
    }

    @Test("from(displayName:) 对未知名称返回 nil")
    func fromDisplayNameUnknownReturnsNil() {
        #expect(AgentType.from(displayName: "NotAnAgent") == nil)
        #expect(AgentType.from(displayName: "") == nil)
    }

    @Test("from(displayName:) 支持 rawValue 与大小写差异")
    func fromDisplayNameAcceptsRawValueAndCaseVariants() {
        #expect(AgentType.from(displayName: "opencode") == .opencode)
        #expect(AgentType.from(displayName: "OPENCLAW") == .openclaw)
        #expect(AgentType.from(displayName: "Claude Code 1.2.3") == .claude)
    }

    @Test("from(displayName:) 认得代理自报的名字和用户平时的叫法", arguments: [
        ("gemini-cli", AgentType.gemini),
        ("Kimi Code CLI", .kimi),
        ("cursor", .cursor),
        ("github-copilot", .githubCopilot),
        ("Copilot CLI", .githubCopilot),
        ("kiro", .kiroCli),
        ("Mistral Vibe", .vibe),
        ("docker", .dockerAgent),
        ("Grok", .grok),
        ("Kilo", .kilo),
        ("Amp ACP Agent", .amp),
        ("GitLab Duo CLI", .duo),
        ("My Devin", .devin),
    ])
    func fromDisplayNameAcceptsOtherNames(name: String, type: AgentType) {
        #expect(AgentType.from(displayName: name) == type)
    }

    @Test("from(displayName:) 不把碰巧含有短名字的词当成代理", arguments: ["example", "a", "aider"])
    func fromDisplayNameIgnoresCoincidences(name: String) {
        #expect(AgentType.from(displayName: name) == nil)
    }
}
