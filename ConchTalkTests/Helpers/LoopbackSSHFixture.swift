/// 文件说明：LoopbackSSHFixture，本机 SSH 服务端加上 App 的会话管理器，供连接流程测试共用。
import Foundation
@testable import ConchTalk

/// 一台本机 SSH 服务端，加上与 App 相同装配方式的会话管理器和确认中心。
struct LoopbackSSHFixture {
    let ssh: LoopbackSSHServer
    let store: KnownHostsStore
    let prompts = HostKeyPromptCenter()
    let manager: SSHSessionManager
    let keychain = MockKeychainService()
    let server: Server
    private let storeURL: URL

    init(home: String? = nil, agent: LoopbackSSHServer.Agent? = nil, files: [String: StandInFile] = [:]) async throws {
        ssh = try await LoopbackSSHServer.start(home: home, agent: agent, files: files)
        storeURL = FileManager.default.temporaryDirectory.appendingPathComponent("known-hosts-\(UUID().uuidString).json")
        store = KnownHostsStore(fileURL: storeURL)
        manager = SSHSessionManager(knownHostsStore: store, hostKeyPrompter: prompts)
        server = Server(name: "Loopback", host: "127.0.0.1", port: ssh.port, username: "tester", authMethod: .password)
        try keychain.savePassword("any", forServer: server.id)
    }

    func connect() -> Task<Void, Error> {
        Task { try await manager.ensureConnected(to: server, password: "any", keychainService: keychain) }
    }

    func connectAccepting() async throws {
        let connection = connect()
        let prompt = try await nextPrompt()
        prompts.answer(.accept, for: prompt.id)
        try await connection.value
    }

    func nextPrompt() async throws -> HostKeyPrompt {
        while true {
            if let prompt = prompts.pending { return prompt }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func tearDown() async {
        await manager.disconnectAll()
        await ssh.stop()
        try? FileManager.default.removeItem(at: storeURL)
        try? FileManager.default.removeItem(at: storeURL.appendingPathExtension("lock"))
    }
}
