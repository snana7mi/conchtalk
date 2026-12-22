/// 文件说明：HostKeyFirstConnectionTests，用本机 SSH 服务端验证主机密钥确认的完整连接流程。
import Foundation
import Testing
@testable import ConchTalk

@Suite("首次连接确认主机密钥", .timeLimit(.minutes(1)))
struct HostKeyFirstConnectionTests {
    @Test("确认后连接成功并记住指纹，再次连接不再询问")
    func acceptingConnectsAndRemembers() async throws {
        let fixture = try await LoopbackSSHFixture()
        let connection = fixture.connect()
        let prompt = try await fixture.nextPrompt()
        #expect(prompt.admission == .firstUse(fingerprint: fixture.ssh.fingerprint))
        fixture.prompts.answer(.accept, for: prompt.id)
        try await connection.value
        #expect(await fixture.manager.isConnected(serverID: fixture.server.id))
        #expect(await fixture.store.list().map(\.fingerprint) == [fixture.ssh.fingerprint])

        await fixture.manager.disconnect(from: fixture.server.id)
        try await fixture.connect().value
        #expect(await fixture.manager.isConnected(serverID: fixture.server.id))
        await fixture.tearDown()
    }

    /// 握手有 10 秒登录超时。等用户核对指纹时如果还占着连接，看久一点就会失败。
    @Test("等待确认期间不占用 SSH 连接")
    func noConnectionIsHeldWhileWaiting() async throws {
        let fixture = try await LoopbackSSHFixture()
        let connection = fixture.connect()
        let prompt = try await fixture.nextPrompt()
        while fixture.ssh.openConnections > 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(fixture.ssh.totalConnections == 1)
        fixture.prompts.answer(.accept, for: prompt.id)
        try await connection.value
        #expect(fixture.ssh.totalConnections == 2)
        await fixture.tearDown()
    }

    @Test("拒绝后不保存指纹，也不再重连")
    func rejectingStopsConnecting() async throws {
        let fixture = try await LoopbackSSHFixture()
        let connection = fixture.connect()
        let prompt = try await fixture.nextPrompt()
        fixture.prompts.answer(.reject, for: prompt.id)
        await #expect(throws: SSHError.hostKeyRejected(
            host: "127.0.0.1", stored: nil, received: fixture.ssh.fingerprint
        )) { try await connection.value }
        #expect(await fixture.store.list().isEmpty)
        #expect(fixture.ssh.totalConnections == 1)
        await fixture.tearDown()
    }

    @Test("密钥变化时对照新旧指纹，接受后改用新密钥")
    func changedKeyIsConfirmedAgain() async throws {
        let fixture = try await LoopbackSSHFixture()
        let original = fixture.ssh.fingerprint
        try await fixture.connectAccepting()
        await fixture.manager.disconnect(from: fixture.server.id)
        fixture.ssh.rotateHostKey()

        let connection = fixture.connect()
        let prompt = try await fixture.nextPrompt()
        #expect(prompt.admission == .changed(stored: original, received: fixture.ssh.fingerprint))
        fixture.prompts.answer(.accept, for: prompt.id)
        try await connection.value
        #expect(await fixture.store.list().map(\.fingerprint) == [fixture.ssh.fingerprint])
        await fixture.tearDown()
    }

    @Test("用户确认期间密钥又变了，不会直接放行新密钥")
    func keySwappedDuringConfirmationIsNotTrusted() async throws {
        let fixture = try await LoopbackSSHFixture()
        let shown = fixture.ssh.fingerprint
        let connection = fixture.connect()
        let prompt = try await fixture.nextPrompt()
        fixture.ssh.rotateHostKey()
        fixture.prompts.answer(.accept, for: prompt.id)

        let secondPrompt = try await fixture.nextPrompt()
        #expect(secondPrompt.admission == .changed(stored: shown, received: fixture.ssh.fingerprint))
        fixture.prompts.answer(.reject, for: secondPrompt.id)
        await #expect(throws: SSHError.self) { try await connection.value }
        #expect(await fixture.manager.isConnected(serverID: fixture.server.id) == false)
        await fixture.tearDown()
    }

    @Test("取消连接会收起确认，不保存指纹")
    func cancellingWithdrawsThePrompt() async throws {
        let fixture = try await LoopbackSSHFixture()
        let connection = fixture.connect()
        _ = try await fixture.nextPrompt()
        connection.cancel()
        await #expect(throws: CancellationError.self) { try await connection.value }
        #expect(fixture.prompts.pending == nil)
        #expect(await fixture.store.list().isEmpty)
        await fixture.tearDown()
    }

    /// 后台唤醒时没有界面可以点，等确认会一直占着后台任务，直到系统终止 App。
    @Test("健康检查遇到未信任的服务器直接报告，不弹确认")
    func healthCheckNeverPrompts() async throws {
        let fixture = try await LoopbackSSHFixture()
        let result = await HealthCheckProber.probe(
            server: fixture.server,
            thresholds: .default,
            sshManager: fixture.manager,
            keychain: fixture.keychain
        )
        #expect(throws: SSHError.hostKeyConfirmationRequired(
            host: "127.0.0.1", fingerprint: fixture.ssh.fingerprint
        )) { try result.get() }
        #expect(fixture.prompts.pending == nil)
        await fixture.tearDown()
    }

    /// 批量页是弹窗，根界面的指纹确认弹不到它上面。等确认会让用户一直看到转圈。
    @Test("批量任务遇到未信任的服务器直接报告原因，不弹确认")
    func batchReportsUnconfirmedServer() async throws {
        let fixture = try await LoopbackSSHFixture()
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let executor = LiveServerBatchExecutor(
            sshManager: fixture.manager,
            keychain: fixture.keychain,
            coordinator: ChatViewModelTestSupport.makeCoordinator(store: store, sshManager: fixture.manager),
            messages: ChatMessageRepository(store: store)
        )
        let result = await executor.run(server: fixture.server, prompt: "uptime")
        #expect(!result.succeeded)
        #expect(result.summary == SSHError.hostKeyConfirmationRequired(
            host: "127.0.0.1", fingerprint: fixture.ssh.fingerprint
        ).localizedDescription)
        #expect(fixture.prompts.pending == nil)
        await fixture.tearDown()
    }
}
