/// 文件说明：DirectAgentStreamTests，经本机 SSH 服务端走完整条链路，验证代理的回答原样到达聊天。
import Foundation
import Testing
@testable import ConchTalk

@Suite("直连代理的回答经 SSH 到达聊天", .timeLimit(.minutes(1)))
@MainActor
struct DirectAgentStreamTests {
    @Test("长回答不丢字、不乱序，代理中途退出也一样", arguments: [AgentType.claude, .codex, .opencode], [false, true])
    func longAnswerArrivesIntact(type: AgentType, exits: Bool) async throws {
        let answer = (1...200).map { "第\($0)步：检查服务配置。" }
        let standIn = StandInAgent(type: type, answer: answer, exits: exits)
        let fixture = try await LoopbackSSHFixture(agent: standIn.reply)
        try await fixture.connectAccepting()
        let client = try #require(await fixture.manager.getClient(for: fixture.server.id)?.citadelClient)

        // 测试服务端会在本机真的执行 App 发来的命令，路径必须是任何进程都不会用到的
        let agent = AgentInfo(type: type, path: "/conchtalk-test/\(UUID().uuidString)/agent", version: nil)
        let coordinator = DirectSessionCoordinator()
        await coordinator.connect(agent: agent, cwd: "/tmp", sshClient: client)
        try #require(coordinator.state.lifecycle == .connected)

        coordinator.sendPrompt("检查一下")
        var said = ""
        for await event in coordinator.events {
            guard case .turnReady(let messages) = event else { continue }
            said = messages.map(\.content).joined()
            break
        }
        #expect(said == answer.joined())
        await fixture.tearDown()
    }
}
