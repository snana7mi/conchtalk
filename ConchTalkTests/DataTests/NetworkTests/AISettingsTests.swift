/// 文件说明：AISettingsTests，验证用户自有 AI 配置持久化。
import Testing
@testable import ConchTalk
import Foundation

/// AISettingsTests：
/// 覆盖 endpoint、API key、model 与 API 格式的本地保存。
@Suite("AISettings", .serialized)
struct AISettingsTests {
    private let keys = [
        "aiAPIKey",
        "aiEndpointURL",
        "aiBaseURL",
        "aiModelName",
        "aiMaxContextTokensK",
        "aiAPIFormat",
        "aiPermissionLevel",
        "aiMaxOutputTokens",
        "aiThinkingLevel",
    ]

    private func clearDefaults() {
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    @Test("保存并加载用户自有 AI 路线")
    func savesAndLoadsOwnedAIRoute() throws {
        clearDefaults()
        defer { clearDefaults() }
        let keychain = MockKeychainService()
        let settings = AISettings(
            apiKey: "sk-user-owned",
            endpointURL: "https://ai.example.com/v1/chat/completions",
            modelName: "user-model",
            maxContextTokensK: 64,
            apiFormat: .openAI,
            permissionLevel: .strict
        )

        settings.save(keychainService: keychain)
        let loaded = AISettings.load(keychainService: keychain)

        #expect(loaded.apiKey == "sk-user-owned")
        #expect(loaded.endpointURL == "https://ai.example.com/v1/chat/completions")
        #expect(loaded.modelName == "user-model")
        #expect(loaded.maxContextTokensK == 64)
        #expect(loaded.apiFormat == .openAI)
        #expect(loaded.permissionLevel == .strict)
        #expect(UserDefaults.standard.object(forKey: "aiAPIKey") == nil)
    }

    @Test("每种接口格式保存后，请求发到对应的接口", arguments: [
        (APIFormat.openAI, "openai", "/v1/chat/completions"),
        (.openAIResponses, "openai-responses", "/v1/responses"),
        (.anthropic, "anthropic", "/v1/messages"),
        (.gemini, "gemini", "/v1/models/m:streamGenerateContent"),
    ])
    func usesChosenFormat(format: APIFormat, storedValue: String, path: String) async {
        clearDefaults()
        defer { clearDefaults() }
        let keychain = MockKeychainService()
        AISettings(
            apiKey: "k",
            endpointURL: "https://api.example.com/v1",
            modelName: "m",
            maxContextTokensK: 64,
            apiFormat: format,
            permissionLevel: .standard
        ).save(keychainService: keychain)
        #expect(UserDefaults.standard.string(forKey: "aiAPIFormat") == storedValue)

        let api = ScriptedAPI([.http(status: 401, body: "{}")])
        let service = UserAIService(
            keychainService: keychain,
            toolRegistry: ToolRegistry(tools: []),
            skillRegistry: SkillRegistry(preloaded: []),
            executor: AIRequestExecutor(session: api.session)
        )
        for await _ in service.sendMessageStreaming("hi", conversationHistory: [], serverContext: "") {}
        #expect(api.paths == [path])
    }

    /// 接口设置是全局的，所以放在这个依次执行的 Suite 里。
    @Test("主对话的请求里有记忆工具，存下的事实出现在之后的请求里")
    @MainActor
    func chatCanUseMemory() async throws {
        clearDefaults()
        defer { clearDefaults() }
        let keychain = MockKeychainService()
        AISettings(
            apiKey: "k", endpointURL: "https://api.example.com/v1", modelName: "m", maxContextTokensK: 64,
            apiFormat: .openAI, permissionLevel: .standard
        ).save(keychainService: keychain)
        let api = ScriptedAPI([
            .http(body: ScriptedAPI.events([
                #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","type":"function","function":{"name":"memory_write","arguments":"{\"content\":\"应用在 3017 端口\",\"explanation\":\"x\"}"}}]}}]}"#,
                #"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
            ])),
            .http(body: ScriptedAPI.events([#"{"choices":[{"delta":{"content":"记住了"},"finish_reason":"stop"}]}"#])),
            .http(body: ScriptedAPI.events([#"{"choices":[{"delta":{"content":"3017"},"finish_reason":"stop"}]}"#])),
        ])
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let baseTools = ToolRegistry(tools: [ReadFileTool()])
        let aiService = UserAIService(
            keychainService: keychain, toolRegistry: baseTools, skillRegistry: SkillRegistry(preloaded: []),
            executor: AIRequestExecutor(session: api.session)
        )
        let memory = MemoryService(store: store, aiService: aiService)
        let sshManager = SSHSessionManager()
        sshManager.store = store
        let server = TestFixtures.makeServer(id: UUID())
        sshManager.registerClientForTesting(serverID: server.id, client: NIOSSHClient())
        let coordinator = ChatViewModelTestSupport.makeCoordinator(
            store: store, sshManager: sshManager, toolRegistry: baseTools, aiService: aiService, memoryService: memory
        )

        #expect(await coordinator.runPrompt(server: server, prompt: "记住：应用在 3017 端口", history: []).assistantText == "记住了")
        #expect(try await memory.facts(for: server.id).map(\.content) == ["应用在 3017 端口"])
        _ = await coordinator.runPrompt(server: server, prompt: "哪个端口？", history: [])

        let requests = api.requests
        #expect(requests.count == 3)
        for request in requests {
            let tools = (request["tools"] as? [[String: Any]])?.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
            #expect(tools == ["read_file", "memory_write"])
        }
        func systemPrompt(_ request: [String: Any]) -> String { ((request["messages"] as? [[String: Any]])?.first?["content"] as? String) ?? "" }
        #expect(!systemPrompt(requests[0]).contains("应用在 3017 端口"))
        #expect(systemPrompt(requests[2]).contains("saved at the user's request: 应用在 3017 端口"))
    }

    @Test("上下文窗口可独立读取且使用 token 单位")
    func loadsMaxContextTokensWithoutFullSettings() {
        clearDefaults()
        defer { clearDefaults() }

        #expect(AISettings.loadMaxContextTokens() == 128_000)
        UserDefaults.standard.set(64, forKey: "aiMaxContextTokensK")
        #expect(AISettings.loadMaxContextTokens() == 64_000)
    }

    @Test("最大输出 token 与思考力度：默认自动 / 模型默认，可保存并读回")
    func savesOutputAndThinkingSettings() {
        clearDefaults()
        defer { clearDefaults() }
        let keychain = MockKeychainService()

        let defaults = AISettings.load(keychainService: keychain)
        #expect(defaults.maxOutputTokens == 0)
        #expect(defaults.thinkingLevel == .modelDefault)

        var settings = AISettings(
            apiKey: "k",
            endpointURL: "https://api.anthropic.com",
            modelName: "claude-opus-4-6",
            maxContextTokensK: 200,
            apiFormat: .anthropic,
            permissionLevel: .standard
        )
        #expect(settings.resolvedMaxOutputTokens() == 32_000)
        settings.maxOutputTokens = 20_000
        settings.thinkingLevel = .high
        settings.save(keychainService: keychain)

        let loaded = AISettings.load(keychainService: keychain)
        #expect(loaded.maxOutputTokens == 20_000)
        #expect(loaded.thinkingLevel == .high)
        #expect(loaded.resolvedMaxOutputTokens() == 20_000)

        // 过小的用户值抬到 1024 下限
        settings.maxOutputTokens = 100
        #expect(settings.resolvedMaxOutputTokens() == 1024)
    }
}
