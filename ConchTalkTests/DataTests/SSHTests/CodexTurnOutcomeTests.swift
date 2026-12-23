/// 文件说明：CodexTurnOutcomeTests，经本机 SSH 服务端走完整条链路，验证 Codex 的一轮没有正常完成时聊天里看到什么。
import Foundation
import Testing
@testable import ConchTalk

@Suite("Codex 的一轮怎样结束", .timeLimit(.minutes(1)))
@MainActor
struct CodexTurnOutcomeTests {
    // MARK: - 没有正常完成

    /// 一种没有正常完成的结局，以及聊天里应该看到的内容。
    struct Ending: CustomTestStringConvertible, Sendable {
        let testDescription: String
        let script: ScriptedCodex.Script
        let shown: [String]
    }

    private nonisolated static let limit = "You've hit your usage limit. Visit https://chatgpt.com/codex/settings/usage to purchase more credits"
    private nonisolated static let expired = "Your access token could not be refreshed because your refresh token has expired. Please log out and sign in again."

    nonisolated static let endings: [Ending] = [
        Ending(testDescription: "先报错，再结束", script: { [[
            .accepted($0, turn: "turn-1"), .started("turn-1"), .said("先看看服务。"), .ran("systemctl status nginx"),
            .error(limit, willRetry: false), .completed("turn-1", status: "failed", reason: limit),
        ]] }, shown: ["先看看服务。", "systemctl status nginx", "Error: \(limit)"]),
        Ending(testDescription: "只有结束通知带着原因", script: { [[
            .accepted($0, turn: "turn-1"), .started("turn-1"), .completed("turn-1", status: "failed", reason: expired),
        ]] }, shown: ["Error: \(expired)"]),
        Ending(testDescription: "报错时说了原因，结束时只说被中断", script: { [[
            .accepted($0, turn: "turn-1"), .started("turn-1"), .error(limit, willRetry: false), .completed("turn-1", status: "interrupted"),
        ]] }, shown: ["Error: \(limit)"]),
        Ending(testDescription: "还没开始就报错，后面没有结束通知", script: { [[
            .accepted($0, turn: "turn-1"), .error(limit, willRetry: false),
        ]] }, shown: ["Error: \(limit)"]),
        Ending(testDescription: "用户没有取消却被中断", script: { [[
            .accepted($0, turn: "turn-1"), .started("turn-1"), .said("先看看服务。"), .completed("turn-1", status: "interrupted"),
        ]] }, shown: ["先看看服务。", "Error: \(CodexError(turnError: nil).localizedDescription)"]),
        Ending(testDescription: "拒绝了 turn/start", script: { [[
            .refusal($0, "failed to load configuration: invalid type"),
        ]] }, shown: ["Error: failed to load configuration: invalid type"]),
    ]

    @Test("说明 Codex 给的原因，先前的内容还在，下一条提示照常", arguments: endings)
    func showsReason(ending: Ending) async throws {
        let codex = ScriptedCodex(turns: [ending.script, Self.answer(turn: "turn-2")])
        try await withChat(with: codex) { chat in
            let shown = await ask("部署", in: chat)
            #expect(shown == ending.shown)
            let next = await ask("再试一次", in: chat)
            #expect(next == ["好了"])
        }
    }

    @Test("App 没等到结束通知、自己结束的一轮，通知迟到了也不影响下一轮")
    func lateEndOfFailedTurn() async throws {
        let codex = ScriptedCodex(turns: [
            { [[.accepted($0, turn: "turn-1"), .error(Self.limit, willRetry: false)]] },
            Self.answer(turn: "turn-2", after: .completed("turn-1", status: "failed", reason: Self.limit)),
        ])
        try await withChat(with: codex) { chat in
            _ = await ask("部署", in: chat)
            let next = await ask("看下日志", in: chat) { await approve(in: chat, after: .seconds(0.2)) }
            #expect(next == ["好了"])
        }
    }

    @Test("thread/start 被拒绝就是没有连上，并说明原因")
    func refusedThread() async throws {
        let codex = ScriptedCodex(turns: [], threadStart: { .refusal($0, "failed to load configuration: invalid type") })
        try await withChat(with: codex) { chat in
            #expect(chat.state.lifecycle == .failed(message: "failed to load configuration: invalid type"))
        }
    }

    // MARK: - 不该结束

    @Test("Codex 会自己重试的错误、别的 thread 的错误和结束，都不结束这一轮", arguments: [
        CodexLine.error("Reconnecting... 1/5", willRetry: true),
        .error(limit, willRetry: false, turn: "turn-9", thread: "sub-agent"),
        .completed("turn-9", thread: "sub-agent"),
    ])
    func keepsGoing(notification: CodexLine) async throws {
        let codex = ScriptedCodex(turns: [{ [
            [.accepted($0, turn: "turn-1"), .started("turn-1"), notification],
            [.said("好了"), .completed("turn-1")],
        ] }])
        try await withChat(with: codex) { chat in
            // 报错以后没有下文的一轮，App 过 1 秒会自己结束它，所以要等得更久
            let shown = await ask("部署", in: chat) { await approve(in: chat, after: .seconds(1.5)) }
            #expect(shown == ["好了"])
        }
    }

    // MARK: - 用户取消

    @Test("取消时说明要停哪一轮，它迟到的结束通知不影响下一轮")
    func lateEndOfCanceledTurn() async throws {
        let codex = ScriptedCodex(turns: [
            { [[.accepted($0, turn: "turn-1"), .started("turn-1"), .said("先看看服务。")], []] },
            Self.answer(turn: "turn-2", after: .completed("turn-1", status: "interrupted")),
        ], interrupts: [{ [[.reply($0)]] }])
        try await withChat(with: codex) { chat in
            let canceled = await ask("部署", in: chat) { chat.cancelPrompt() }
            #expect(canceled == ["先看看服务。"])
            let next = await ask("看下日志", in: chat) { await approve(in: chat, after: .seconds(0.2)) }
            #expect(next == ["好了"])
        }
        #expect(summary(of: codex) == ["部署", "停下 thread-1 turn-1", "看下日志"])
    }

    @Test("Codex 还没答复就取消，也能让它停下，之后才发下一条提示")
    func cancelBeforeReply() async throws {
        let codex = ScriptedCodex(turns: [
            // 第一次审批时取消，第二次审批时取消已经处理完
            { [[], [], [.accepted($0, turn: "turn-1")]] },
            Self.answer(turn: "turn-2"),
        ], interrupts: [
            { [[.refusal($0, "no active turn to interrupt"), .started("turn-1")]] },
        ])
        try await withChat(with: codex) { chat in
            let canceled = await ask("部署", in: chat) { chat.cancelPrompt() }
            #expect(canceled == [])
            let next = await ask("看下日志", in: chat) { chat.resolvePermission(approved: true) }
            #expect(next == ["好了"])
        }
        #expect(summary(of: codex) == ["部署", "停下 thread-1 turn-1", "停下 thread-1 turn-1", "看下日志"])
    }

    @Test("等上一轮停下时又取消的提示，不再发出去")
    func cancelWhileWaiting() async throws {
        let codex = ScriptedCodex(turns: [
            { [[.accepted($0, turn: "turn-1"), .started("turn-1")], []] },
            Self.answer(turn: "turn-2"),
        ], interrupts: [{ [[.reply($0)]] }])
        try await withChat(with: codex) { chat in
            _ = await ask("部署", in: chat) {
                chat.cancelPrompt()
                // 紧接着就发，这时上一条提示还没有收尾
                chat.sendPrompt("重启")
            }
            // 最多等上一轮 1 秒，在这之前取消
            try await Task.sleep(for: .seconds(0.2))
            chat.cancelPrompt()
            try await Task.sleep(for: .seconds(1.3))
            let next = await ask("看下日志", in: chat)
            #expect(next == ["好了"])
        }
        #expect(summary(of: codex) == ["部署", "停下 thread-1 turn-1", "看下日志"])
    }

    @Test("又取消一次，也要重新等 Codex 停下")
    func cancelTwice() async throws {
        let codex = ScriptedCodex(turns: [
            { [[.accepted($0, turn: "turn-1"), .started("turn-1")], []] },
            { [[.accepted($0, turn: "turn-2"), .started("turn-2")], []] },
            Self.answer(turn: "turn-3"),
        ], interrupts: [{ [[.reply($0)]] }, { [[.reply($0)]] }])
        try await withChat(with: codex) { chat in
            _ = await ask("部署", in: chat) { chat.cancelPrompt() }
            // 第一次已经等完了，没有提示用到它的结果
            try await Task.sleep(for: .seconds(1.3))
            _ = await ask("重启", in: chat) { chat.cancelPrompt() }
            let next = await ask("看下日志", in: chat)
            #expect(next == ["好了"])
        }
    }

    // MARK: - 模式

    @Test("选的模式连同模型和推理强度一起发出去")
    func chosenMode() async throws {
        let codex = ScriptedCodex(turns: ["turn-1", "turn-2", "turn-3"].map(Self.answer))
        try await withChat(with: codex) { chat in
            try await chat.session?.setMode(modeId: "plan")
            let first = await ask("想个办法", in: chat)
            let second = await ask("再想想", in: chat)
            try await chat.session?.setModel(modelId: "gpt-5.5-mini")
            try await chat.session?.setMode(modeId: "default")
            let third = await ask("动手吧", in: chat)
            #expect([first, second, third] == [["好了"], ["好了"], ["好了"]])
        }
        let modes = codex.turnRequests.map { $0.params["collaborationMode"] as? NSObject }
        #expect(modes == [
            // 这个模式自己指定了推理强度，模型沿用 thread 的，不是目录里的默认模型
            ["mode": "plan", "settings": ["model": "gpt-5.5", "reasoning_effort": "medium", "developer_instructions": NSNull()]] as NSDictionary,
            nil,
            ["mode": "default", "settings": ["model": "gpt-5.5-mini", "reasoning_effort": "high", "developer_instructions": NSNull()]] as NSDictionary,
        ])
    }

    // MARK: - 辅助

    private nonisolated static func answer(turn: String) -> ScriptedCodex.Script {
        { [[.accepted($0, turn: turn), .started(turn), .said("好了"), .completed(turn)]] }
    }

    /// 上一轮的通知 `late` 迟到，混进了这一轮。审批让它有时间起作用。
    private nonisolated static func answer(turn: String, after late: CodexLine) -> ScriptedCodex.Script {
        { [[.accepted($0, turn: turn), late, .started(turn)], [.said("好了"), .completed(turn)]] }
    }

    /// 过一会儿再批准。这一轮要是被别的通知误结束，会在这段时间里露出来。
    private func approve(in chat: DirectSessionCoordinator, after delay: Duration) async {
        try? await Task.sleep(for: delay)
        chat.resolvePermission(approved: true)
    }

    /// Codex 收到的提示和中断，按先后顺序。
    private func summary(of codex: ScriptedCodex) -> [String] {
        codex.turnRequests.map { method, params in
            guard method == "turn/start" else {
                return "停下 \(params["threadId"] as? String ?? "?") \(params["turnId"] as? String ?? "?")"
            }
            return (params["input"] as? [[String: Any]])?.first?["text"] as? String ?? "?"
        }
    }

    /// 经本机 SSH 服务端连上 `codex`，用完断开。
    private func withChat(with codex: ScriptedCodex, _ body: (DirectSessionCoordinator) async throws -> Void) async throws {
        let fixture = try await LoopbackSSHFixture(agent: codex.reply)
        do {
            try await fixture.connectAccepting()
            let client = try #require(await fixture.manager.getClient(for: fixture.server.id)?.citadelClient)
            // 测试服务端会在本机真的执行 App 发来的命令，路径必须是任何进程都不会用到的
            let agent = AgentInfo(type: .codex, path: "/conchtalk-test/\(UUID().uuidString)/agent", version: nil)
            let chat = DirectSessionCoordinator()
            await chat.connect(agent: agent, cwd: "/tmp", sshClient: client)
            try await body(chat)
        } catch {
            await fixture.tearDown()
            throw error
        }
        await fixture.tearDown()
    }

    /// 发一条提示，返回这一轮在聊天里留下的内容。Codex 请求审批时执行 `onApproval`。
    /// 带闭包时不要写在 `#expect` 里面：宏展开以后，它会和旁边的闭包重名，执行的都是同一个。
    private func ask(
        _ prompt: String, in chat: DirectSessionCoordinator, onApproval: @escaping @MainActor () async -> Void = {}
    ) async -> [String] {
        chat.sendPrompt(prompt)
        let reading = Task { @MainActor in
            var shown: [String] = []
            var hasBegun = false
            for await event in chat.events {
                switch event {
                case .messageReady(let message) where message.role == .user: hasBegun = message.content == prompt
                case .messageReady(let message): shown.append(message.content)
                case .turnReady(let messages): shown += messages.map(\.content)
                case .permissionRequested: await onApproval()
                case .lifecycleChanged(.connected) where hasBegun: return shown
                default: break
                }
            }
            return shown + ["（一直没有结束）"]
        }
        let deadline = Task {
            try await Task.sleep(for: .seconds(10))
            reading.cancel()
        }
        defer { deadline.cancel() }
        return await reading.value
    }
}
