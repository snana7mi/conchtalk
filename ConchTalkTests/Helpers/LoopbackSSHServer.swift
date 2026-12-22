/// 文件说明：LoopbackSSHServer，测试用的本机 SSH 服务端，可执行命令、观察连接数并更换主机密钥。
import Crypto
import Foundation
import NIOCore
import NIOPosix
@preconcurrency import NIOSSH
import os
@testable import ConchTalk

/// LoopbackSSHServer：
/// 只监听 127.0.0.1 的随机端口，接受任意密码，收到的命令交给本机 /bin/sh 执行，
/// 让测试不依赖外部服务器就能跑完整的 SSH 流程。
nonisolated final class LoopbackSSHServer: Sendable {
    private struct State {
        var hostKey = Curve25519.Signing.PrivateKey()
        var connections: [ObjectIdentifier: any Channel] = [:]
        var totalConnections = 0
    }

    let port: Int
    private let listener: any Channel
    private let state: OSAllocatedUnfairLock<State>

    private init(port: Int, listener: any Channel, state: OSAllocatedUnfairLock<State>) {
        self.port = port
        self.listener = listener
        self.state = state
    }

    static func start() async throws -> LoopbackSSHServer {
        let state = OSAllocatedUnfairLock(uncheckedState: State())
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                let hostKey = state.withLockUnchecked { state in
                    state.connections[ObjectIdentifier(channel)] = channel
                    state.totalConnections += 1
                    return state.hostKey
                }
                channel.closeFuture.whenComplete { _ in
                    state.withLockUnchecked { $0.connections[ObjectIdentifier(channel)] = nil }
                }
                return channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(NIOSSHHandler(
                        role: .server(SSHServerConfiguration(
                            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
                            userAuthDelegate: AcceptAnyPassword()
                        )),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: { child, _ in
                            child.pipeline.addHandler(ShellExecHandler())
                        }
                    ))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        guard let port = listener.localAddress?.port else {
            throw SSHError.connectionFailed("Loopback server has no port")
        }
        return LoopbackSSHServer(port: port, listener: listener, state: state)
    }

    /// 当前仍然打开的 TCP 连接数。
    var openConnections: Int { state.withLockUnchecked { $0.connections.count } }
    /// 启动以来接受过的 TCP 连接总数。
    var totalConnections: Int { state.withLockUnchecked { $0.totalConnections } }
    /// 当前主机密钥的 SHA-256 指纹，格式与 `KnownHostsStore` 一致。
    var fingerprint: String {
        KnownHostsStore.fingerprint(of: NIOSSHPrivateKey(ed25519Key: state.withLockUnchecked { $0.hostKey }).publicKey)
    }

    /// 模拟服务器重装：之后的连接使用新的主机密钥。
    func rotateHostKey() {
        state.withLockUnchecked { $0.hostKey = Curve25519.Signing.PrivateKey() }
    }

    /// 模拟服务器重启或网络断开：关掉所有现有连接，但继续接受新连接。
    func dropConnections() async {
        for channel in state.withLockUnchecked({ Array($0.connections.values) }) {
            try? await channel.close()
        }
    }

    func stop() async {
        try? await listener.close()
    }
}

nonisolated private struct AcceptAnyPassword: NIOSSHServerUserAuthenticationDelegate {
    let supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = .password

    func requestReceived(
        request: NIOSSHUserAuthenticationRequest,
        responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
    ) {
        responsePromise.succeed(.success)
    }
}

/// 执行客户端发来的命令。与 OpenSSH 一样：进程一退出就发退出码，
/// 但要等所有占着输出的进程都结束才关闭通道。
nonisolated private final class ShellExecHandler: ChannelInboundHandler, Sendable {
    typealias InboundIn = SSHChannelData

    func handlerAdded(context: ChannelHandlerContext) {
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { _ in }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard let request = event as? SSHChannelRequestEvent.ExecRequest else {
            return context.fireUserInboundEventTriggered(event)
        }
        let channel = context.channel
        do {
            try Self.run(request.command, on: channel)
            channel.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
        } catch {
            channel.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil)
        }
    }

    private static func run(_ command: String, on channel: any Channel) throws {
        let stdout = try makePipe()
        let stderr = try makePipe()
        let pid = try spawnShell(command, stdout: stdout.write, stderr: stderr.write)
        close(stdout.write)
        close(stderr.write)

        let finished = DispatchGroup()
        let queue = DispatchQueue(label: "loopback-exec", attributes: .concurrent)
        queue.async(group: finished) { forward(stdout.read, as: .channel, to: channel) }
        queue.async(group: finished) { forward(stderr.read, as: .stdErr, to: channel) }
        queue.async(group: finished) {
            let status = SSHChannelRequestEvent.ExitStatus(exitStatus: Int(waitForExit(of: pid)))
            channel.triggerUserOutboundEvent(status, promise: nil)
        }
        finished.notify(queue: queue) { channel.close(promise: nil) }
    }

    private static func forward(_ descriptor: Int32, as type: SSHChannelData.DataType, to channel: any Channel) {
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        while case let data = handle.availableData, !data.isEmpty {
            let chunk = SSHChannelData(type: type, data: .byteBuffer(ByteBuffer(bytes: data)))
            channel.writeAndFlush(chunk, promise: nil)
        }
    }
}
