/// 文件说明：ReconnectingSSHClient，任务执行期间使用的 SSH 客户端，断线重连后自动换用新连接。
import Foundation
import NIOSSH

/// ReconnectingSSHClient：
/// 重连会产生新的 `NIOSSHClient`。任务如果一直拿着开始时的那个，断线之后的每一步都会报「未连接」。
/// 这里每次调用都取当前连接；正在自动重连时先等它完成。
nonisolated struct ReconnectingSSHClient: SSHClientProtocol {
    private let manager: SSHSessionManager
    private let targetServerID: UUID

    init(manager: SSHSessionManager, serverID: UUID) {
        self.manager = manager
        targetServerID = serverID
    }

    /// 用当前连接执行。连接断在请求发出之前时，等重连后再执行一次；已经发出去的不会重发。
    private func withLiveClient<Result>(_ body: (NIOSSHClient) async throws -> Result) async throws -> Result {
        let client = try await manager.liveClient(for: targetServerID)
        do {
            return try await body(client)
        } catch where Self.wasNeverSent(error) {
            return try await body(manager.liveClient(for: targetServerID))
        }
    }

    private static func wasNeverSent(_ error: any Error) -> Bool {
        if case SSHError.notConnected = error { return true }
        return (error as? NIOSSHError)?.type == .creatingChannelAfterClosure
    }

    // MARK: - 连接

    /// 连接由 `SSHSessionManager` 建立，这里不支持。
    func connect(to server: Server, password: String?, sshKeyData: Data?, keyPassphrase: String?) async throws {
        throw SSHError.connectionFailed("Connections are opened by SSHSessionManager")
    }

    func disconnect() async {
        await manager.disconnect(from: targetServerID)
    }

    var serverID: UUID? { get async { targetServerID } }

    var isConnected: Bool { get async { await manager.isConnected(serverID: targetServerID) } }

    var serverCapabilities: ServerCapabilities {
        get async { await manager.getClient(for: targetServerID)?.serverCapabilities ?? .unknown }
    }

    // MARK: - 命令

    func execute(command: String, timeout: TimeInterval, reclaimOnTimeout: Bool) async throws -> String {
        try await withLiveClient { try await $0.execute(command: command, timeout: timeout, reclaimOnTimeout: reclaimOnTimeout) }
    }

    func run(
        command: String,
        timeout: TimeInterval,
        onOutput: @escaping @Sendable (String) async -> Void
    ) async throws -> RemoteCommandResult {
        try await withLiveClient { try await $0.run(command: command, timeout: timeout, onOutput: onOutput) }
    }

    // MARK: - SFTP

    func sftpReadFile(path: String) async throws -> Data {
        try await withLiveClient { try await $0.sftpReadFile(path: path) }
    }

    func sftpReadPrefix(path: String, maxBytes: Int) async throws -> Data {
        try await withLiveClient { try await $0.sftpReadPrefix(path: path, maxBytes: maxBytes) }
    }

    func sftpWriteFile(path: String, data: Data) async throws {
        try await withLiveClient { try await $0.sftpWriteFile(path: path, data: data) }
    }

    func sftpFileSize(path: String) async throws -> UInt64 {
        try await withLiveClient { try await $0.sftpFileSize(path: path) }
    }

    func sftpListDirectory(path: String) async throws -> [RemoteFileEntry] {
        try await withLiveClient { try await $0.sftpListDirectory(path: path) }
    }

    func sftpWriteFileChunked(
        path: String,
        data: Data,
        chunkSize: Int,
        onProgress: @escaping @Sendable (Int64, Int64) async -> Void
    ) async throws {
        try await withLiveClient { try await $0.sftpWriteFileChunked(path: path, data: data, chunkSize: chunkSize, onProgress: onProgress) }
    }
}
