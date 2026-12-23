/// 文件说明：ConnectionLossTests，用本机 SSH 服务端验证断线能马上发现，并区分意外断线与主动断开。
import Foundation
import Testing
@testable import ConchTalk

@Suite("连接中断", .timeLimit(.minutes(1)))
struct ConnectionLossTests {
    /// 只靠保活要一分半以上才能发现断线。
    @Test("服务器断开后马上发现，并用原来的密码自动重连")
    func reconnectsRightAfterTheServerDrops() async throws {
        let fixture = try await LoopbackSSHFixture()
        try await fixture.connectAccepting()
        let connectionsBefore = fixture.ssh.totalConnections
        let firstClient = try #require(fixture.manager.getClient(for: fixture.server.id))

        await fixture.ssh.dropConnections()
        while await firstClient.isConnected {
            try await Task.sleep(for: .milliseconds(10))
        }
        while !(await fixture.manager.isConnected(serverID: fixture.server.id)) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(fixture.ssh.totalConnections == connectionsBefore + 1)
        #expect(fixture.manager.activeConnectionIDs.contains(fixture.server.id))
        await fixture.tearDown()
    }

    /// 聊天页的检查可能正好落在自动重连途中，得到的必须是这次重连的结果。
    @Test("已经在自动重连时，再次要求重连会等到同一个结果")
    func joinsTheRunningReconnect() async throws {
        let fixture = try await LoopbackSSHFixture()
        try await fixture.connectAccepting()
        let connectionsBefore = fixture.ssh.totalConnections
        let manager = fixture.manager

        let results = await withTaskGroup(of: Bool.self) { group in
            await manager.getClient(for: fixture.server.id)?.disconnect()
            for _ in 0..<3 {
                group.addTask {
                    await manager.reconnectWithBackoff(server: fixture.server, password: "any", keychainService: fixture.keychain)
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(results == [true, true, true])
        #expect(fixture.ssh.totalConnections == connectionsBefore + 1)
        #expect(manager.reconnectProgress.isEmpty)
        await fixture.tearDown()
    }

    /// 确认窗口可能弹不出来。一直等的话，这台服务器的其他操作都会卡住。
    @Test("自动重连时密钥变了：不询问、不重试，之后用户自己连接时再确认")
    func reconnectNeverAsksAboutAChangedKey() async throws {
        let fixture = try await LoopbackSSHFixture()
        try await fixture.connectAccepting()
        fixture.ssh.rotateHostKey()
        let connectionsBefore = fixture.ssh.totalConnections

        await fixture.ssh.dropConnections()
        while fixture.ssh.totalConnections == connectionsBefore { try await Task.sleep(for: .milliseconds(10)) }
        while fixture.manager.hasClientOrIsReconnecting(for: fixture.server.id) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(fixture.prompts.pending == nil)
        #expect(fixture.ssh.totalConnections == connectionsBefore + 1)

        try await fixture.connectAccepting()
        #expect(await fixture.manager.isConnected(serverID: fixture.server.id))
        await fixture.tearDown()
    }

    @Test("主动断开后不会自动重连")
    func explicitDisconnectStaysDisconnected() async throws {
        let fixture = try await LoopbackSSHFixture()
        try await fixture.connectAccepting()
        let connectionsBefore = fixture.ssh.totalConnections

        await fixture.manager.disconnect(from: fixture.server.id)
        while fixture.ssh.openConnections > 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        // 断线回调是异步的，留出时间确认它没有触发重连
        try await Task.sleep(for: .milliseconds(500))
        #expect(fixture.ssh.totalConnections == connectionsBefore)
        #expect(await fixture.manager.isConnected(serverID: fixture.server.id) == false)
        await fixture.tearDown()
    }
}
