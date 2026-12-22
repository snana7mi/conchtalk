import Logging
import NIO
import NIOSSH

// ConchTalk patch: this file does not exist upstream.
//
// `executeCommandStream` only ends once the channel closes. A background child that inherited
// the command's output keeps the channel open for as long as it runs, and a connection lost
// half-way ends the stream without an error, which looks like success. Here the exit status is
// an event of its own, so the caller can tell these cases apart.
extension SSHClient {
    public enum CommandEvent: Sendable {
        case stdout(ByteBuffer)
        case stderr(ByteBuffer)
        case exitStatus(Int)
        /// The signal name without the `SIG` prefix, such as `KILL`.
        case exitSignal(String)
    }

    /// A command started with `startCommand(_:)`.
    public struct RunningCommand: Sendable {
        /// Ends when the channel closes. No exit event before the end means the server never reported one.
        public let events: AsyncThrowingStream<CommandEvent, Error>
        fileprivate let channel: Channel

        /// Closes the channel. The remote process is not signalled.
        public func close() {
            channel.close(promise: nil)
        }
    }

    /// Throws only while the command has not been sent yet. Failures after that end `events`.
    public func startCommand(_ command: String) async throws -> RunningCommand {
        let (events, continuation) = AsyncThrowingStream<CommandEvent, Error>.makeStream()
        let handler = CommandEventHandler(continuation: continuation)

        let channel = try await eventLoop.flatSubmit { [eventLoop, sshHandler = session.sshHandler] in
            let createChannel = eventLoop.makePromise(of: Channel.self)
            sshHandler.value.createChannel(createChannel) { channel, _ in
                channel.pipeline.addHandler(handler)
            }
            eventLoop.scheduleTask(in: .seconds(15)) {
                createChannel.fail(CitadelError.channelCreationFailed)
            }
            return createChannel.futureResult
        }.get()

        channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(
            command: command,
            wantReply: true
        )).whenFailure { error in
            continuation.finish(throwing: error)
            channel.close(promise: nil)
        }
        return RunningCommand(events: events, channel: channel)
    }
}

private final class CommandEventHandler: ChannelInboundHandler, Sendable {
    typealias InboundIn = SSHChannelData

    private let continuation: AsyncThrowingStream<SSHClient.CommandEvent, Error>.Continuation

    init(continuation: AsyncThrowingStream<SSHClient.CommandEvent, Error>.Continuation) {
        self.continuation = continuation
    }

    func handlerAdded(context: ChannelHandlerContext) {
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { error in
            context.fireErrorCaught(error)
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        continuation.finish()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case let status as SSHChannelRequestEvent.ExitStatus:
            continuation.yield(.exitStatus(status.exitStatus))
        case let signal as SSHChannelRequestEvent.ExitSignal:
            continuation.yield(.exitSignal(signal.signalName))
        case is NIOSSH.ChannelFailureEvent:
            continuation.finish(throwing: CitadelError.channelFailure)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let data = unwrapInboundIn(data)
        guard case .byteBuffer(let buffer) = data.data else { return }
        switch data.type {
        case .channel: continuation.yield(.stdout(buffer))
        case .stdErr: continuation.yield(.stderr(buffer))
        default: break
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        continuation.finish(throwing: error)
    }
}
