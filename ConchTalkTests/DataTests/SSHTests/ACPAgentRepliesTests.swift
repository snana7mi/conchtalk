/// 文件说明：ACPAgentRepliesTests，经本机 SSH 服务端验证 App 怎样处理 ACP 代理的登录要求、停止原因和选项。
import Foundation
import Testing
@testable import ConchTalk
@preconcurrency import ACPModel

/// ScriptedACPAgent：按方法名回答的 ACP 代理。没有写明的方法一律回答成功。
private nonisolated struct ScriptedACPAgent: Sendable {
    /// 写法如 `"result":{}` 或 `"error":{…}`。
    let answers: [String: String]
    /// 回答某个方法之前先发出的更新。
    var updates: [String: String] = [:]
    let received = LockedBox<[(method: String, line: String)]>([])

    func reply(to line: String) -> LoopbackSSHServer.AgentReply {
        guard let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let method = request["method"] as? String, let id = request["id"] as? Int else { return .init(lines: []) }
        received.withValue { $0.append((method, line)) }
        let update = updates[method].map {
            #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":\#($0)}}"#
        }
        let answer = answers[method] ?? #""result":{"protocolVersion":1,"agentCapabilities":{},"sessionId":"s1"}"#
        return .init(lines: [update, #"{"jsonrpc":"2.0","id":\#(id),\#(answer)}"#].compactMap { $0 })
    }

    var methods: [String] { received.value.map(\.method) }

    static let signInRequired = #""error":{"code":-32000,"message":"Authentication required"}"#
}

@Suite("ACP 代理的登录、停止原因和选项", .timeLimit(.minutes(1)))
@MainActor
struct ACPAgentRepliesTests {
    /// 连接到代理，把会话和连接的结果（代理的名字）交给 `body`。
    private func connect(
        _ type: AgentType, to agent: ScriptedACPAgent,
        _ body: (_ session: DirectAgentSession, _ result: Result<String, any Error>) async throws -> Void
    ) async throws {
        // 断开时 App 会在本机真的结束它启动的进程，所以报告一个测试自己启动的
        let script = try StandInProcess.makeScript()
        let process = try await StandInProcess(script: script)
        defer {
            process.stop()
            StandInProcess.removeScript(script)
        }
        let identity = process.identity
        let fixture = try await LoopbackSSHFixture { line in
            line.hasPrefix("{") ? agent.reply(to: line) : .init(lines: [StandInAgent.report(identity, startLine: line)])
        }
        try await fixture.connectAccepting()
        let client = try #require(await fixture.manager.getClient(for: fixture.server.id)?.citadelClient)
        let session = DirectAgentSession(agentInfo: AgentInfo(type: type, path: script, version: nil), sshClient: client)
        let result: Result<String, any Error>
        do {
            result = .success(try await session.connect(cwd: "/tmp"))
        } catch {
            result = .failure(error)
        }
        try await body(session, result)
        await session.disconnect()
        await fixture.tearDown()
    }

    /// 连接应当因为没有登录而失败，返回给用户看的说明。
    private func signInText(_ type: AgentType, to agent: ScriptedACPAgent) async throws -> String {
        var text = ""
        try await connect(type, to: agent) { _, result in
            let error = #expect(throws: AgentSignInError.self) { try result.get() }
            text = error?.localizedDescription ?? ""
        }
        return text
    }

    // MARK: - 登录

    @Test("代理要求登录时，说明是哪个代理、怎么登录，不显示错误码")
    func signInRequired() async throws {
        let agent = ScriptedACPAgent(answers: [
            "initialize": #""result":{"protocolVersion":1,"agentCapabilities":{},"authMethods":[{"id":"oauth","name":"Google","description":"Log in with your Google account"},{"id":"key","name":"API key"}]}"#,
            "session/new": ScriptedACPAgent.signInRequired,
        ])
        let text = try await signInText(.gemini, to: agent)
        #expect(text.contains("Gemini CLI"))
        #expect(text.hasSuffix("\nLog in with your Google account\nAPI key"))
        #expect(!text.contains("-32000") && !text.contains("Authentication required"))
        // 只有 Grok 需要这一步，别的代理会打开浏览器等用户
        #expect(agent.methods == ["initialize", "session/new"])
    }

    @Test("知道登录命令时直接给出命令，代理自己说的原因也保留")
    func signInCommand() async throws {
        let agent = ScriptedACPAgent(answers: [
            "session/new": #""error":{"code":-32000,"message":"Your token has expired."}"#,
        ])
        let text = try await signInText(.devin, to: agent)
        #expect(text.contains("devin auth login"))
        #expect(text.hasSuffix("\nYour token has expired."))
    }

    @Test("用到一半才要求登录时也一样说明")
    func signInRequiredDuringPrompt() async throws {
        let agent = ScriptedACPAgent(answers: ["session/prompt": ScriptedACPAgent.signInRequired])
        try await connect(.kilo, to: agent) { session, result in
            let name = try result.get()
            #expect(name == "Kilo Code")
            await #expect(throws: AgentSignInError.self) { try await session.sendPrompt("hi") }
        }
    }

    @Test("Grok 先用服务器上已有的登录，不行再用 API 密钥，然后才新建会话")
    func grokSignsInFirst() async throws {
        let offers = #""result":{"protocolVersion":1,"agentCapabilities":{},"authMethods":[{"id":"grok.com","name":"Browser"},{"id":"xai.api_key","name":"Key"},{"id":"cached_token","name":"Cached"}]}"#

        let signedIn = ScriptedACPAgent(answers: ["initialize": offers])
        try await connect(.grok, to: signedIn) { _, result in
            let name = try result.get()
            #expect(name == "Grok Build")
        }
        #expect(signedIn.methods == ["initialize", "authenticate", "session/new"])
        let request = try #require(signedIn.received.value.first { $0.method == "authenticate" }?.line)
        #expect(request.contains(#""methodId":"cached_token""#))
        #expect(request.contains(#""headless":true"#))

        let signedOut = ScriptedACPAgent(answers: [
            "initialize": offers, "authenticate": #""error":{"code":-32603,"message":"No API key"}"#,
        ])
        let text = try await signInText(.grok, to: signedOut)
        #expect(text.contains("grok login"))
        #expect(text.hasSuffix("\nNo API key"))
        #expect(signedOut.methods == ["initialize", "authenticate", "authenticate"])
    }

    @Test("Grok 没有给出登录方式时直接新建会话")
    func grokWithoutSignIn() async throws {
        let agent = ScriptedACPAgent(answers: [:])
        try await connect(.grok, to: agent) { _, result in
            let name = try result.get()
            #expect(name == "Grok Build")
        }
        #expect(agent.methods == ["initialize", "session/new"])
    }

    // MARK: - 版本

    @Test("代理只支持更新的协议版本时不继续连接")
    func newerProtocolVersion() async throws {
        // 第 2 版的回复格式，和第 1 版不同
        let agent = ScriptedACPAgent(answers: [
            "initialize": #""result":{"protocolVersion":2,"info":{"name":"goose","version":"2.0.0"},"capabilities":{"session":{}}}"#,
        ])
        try await connect(.goose, to: agent) { _, result in
            guard case .failure(ACPConnectionError.unsupportedVersion(2)) = result else {
                Issue.record("没想到的结果：\(result)")
                return
            }
        }
        #expect(agent.methods == ["initialize"])
    }

    // MARK: - 停止原因

    @Test("返回代理为什么停下，认不出的原因和用量不算出错", arguments: [
        (#"{"stopReason":"end_turn"}"#, StopReason.endTurn),
        (#"{"stopReason":"max_tokens"}"#, .maxTokens),
        (#"{"stopReason":"max_turn_requests"}"#, .maxTurnRequests),
        (#"{"stopReason":"refusal"}"#, .refusal),
        (#"{"stopReason":"cancelled"}"#, .cancelled),
        (#"{"stopReason":"paused","usage":"unknown"}"#, .endTurn),
        ("{}", .endTurn),
    ])
    func stopReason(result: String, expected: StopReason) async throws {
        let agent = ScriptedACPAgent(answers: ["session/prompt": #""result":\#(result)"#])
        try await connect(.opencode, to: agent) { session, _ in
            let reason = try await session.sendPrompt("hi")
            #expect(reason == expected)
        }
    }

    // MARK: - 选项

    private static let modeOption = #"{"id":"mode","name":"Mode","category":"mode","type":"select","currentValue":"build","options":[{"value":"build","name":"Build"},{"value":"plan","name":"Plan"}]}"#
    private static let futureOption = #"{"id":"budget","name":"Budget","type":"slider","currentValue":3}"#
    private static func fastOption(_ isOn: Bool) -> String {
        #"{"id":"fast","name":"Fast","type":"boolean","currentValue":\#(isOn)}"#
    }

    /// 选项的当前状态，写成容易比较的文字。
    private func values(of session: DirectAgentSession) async -> [String] {
        await session.configOptions.map { option in
            switch option.kind {
            case .select(let select): "\(option.id.value)=\(select.currentValue.value)"
            case .boolean(let boolean): "\(option.id.value)=\(boolean.currentValue)"
            }
        }
    }

    @Test("代理不接受新的设置时，直接用它说的原因，不带错误码")
    func refusedOption() async throws {
        let agent = ScriptedACPAgent(answers: [
            "session/set_config_option": #""error":{"code":-32602,"message":"This mode needs a paid plan."}"#,
        ])
        try await connect(.kilo, to: agent) { session, result in
            _ = try result.get()
            let error = await #expect(throws: ACPConnectionError.self) {
                try await session.setConfigOption(configId: SessionConfigId("fast"), value: .boolean(true))
            }
            #expect(error?.localizedDescription == "This mode needs a paid plan.")
        }
    }

    @Test("认不出类型的选项只跳过它自己，修改后采用代理回答的新状态")
    func options() async throws {
        let agent = ScriptedACPAgent(
            answers: [
                "session/new": #""result":{"sessionId":"s1","configOptions":[\#(Self.modeOption),\#(Self.futureOption),\#(Self.fastOption(false))]}"#,
                // 打开一个选项，代理同时改了另一个
                "session/set_config_option": #""result":{"configOptions":[\#(Self.modeOption.replacing(#""currentValue":"build""#, with: #""currentValue":"plan""#)),\#(Self.futureOption),\#(Self.fastOption(true))]}"#,
            ],
            updates: ["session/prompt": #"{"sessionUpdate":"config_option_update","configOptions":[\#(Self.futureOption),\#(Self.fastOption(false))]}"#]
        )
        try await connect(.opencode, to: agent) { session, _ in
            #expect(await values(of: session) == ["mode=build", "fast=false"])

            let changes = LockedBox(0)
            await session.setConfigUpdateHandler { changes.withValue { $0 += 1 } }
            try await session.setConfigOption(configId: SessionConfigId("fast"), value: .boolean(true))
            #expect(await values(of: session) == ["mode=plan", "fast=true"])
            #expect(changes.value == 1)

            // 代理自己改了选项
            try await session.sendPrompt("hi")
            #expect(await values(of: session) == ["fast=false"])
        }
        let sent = agent.received.value
        #expect(sent.first?.line.contains(#""session":{"configOptions":{"boolean":{}}}"#) == true)
        let change = try #require(sent.first { $0.method == "session/set_config_option" }?.line)
        #expect(change.contains(#""type":"boolean""#) && change.contains(#""value":true"#))
    }
}
