/// 文件说明：StandInFiles，代替服务器上的 SFTP 应答读文件的请求，供读取远端文件的测试使用。
@preconcurrency import Citadel
import Foundation
import NIOCore
@preconcurrency import NIOSSH

/// StandInFile：
/// 报告的大小可以和内容对不上。/sys 里的文件都写着 4096 字节，日志会在读取途中变短或变长，
/// 对读取的一方来说是同一回事：大小是开始时问到的，内容是后来读到的。
nonisolated struct StandInFile: Sendable {
    let statedSize: Int
    let content: Data
}

/// StandInSFTP：
/// 客户端在通道里打开 SFTP 后，由它按第 3 版协议应答，别的通道原样交给后面的处理器。
/// 只应答查看大小、打开、读取和关闭，其余回答不支持。
nonisolated final class StandInSFTP: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    /// 一次最多给这么多。真实的服务器也会比要的少给，这不代表文件到了末尾。
    private static let largestRead = 32_000

    private let files: [String: StandInFile]
    private var isOpen = false
    private var input = ByteBuffer()

    init(files: [String: StandInFile]) {
        self.files = files
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard let request = event as? SSHChannelRequestEvent.SubsystemRequest, request.subsystem == "sftp" else {
            return context.fireUserInboundEventTriggered(event)
        }
        isOpen = true
        context.channel.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard isOpen else { return context.fireChannelRead(data) }
        guard case .byteBuffer(var bytes) = unwrapInboundIn(data).data else { return }
        input.writeBuffer(&bytes)
        // 一条 SSH 消息可能带来几个请求，也可能只有半个
        while var request = input.readLengthPrefixedSlice(as: UInt32.self) {
            var reply = answer(&request)
            var output = ByteBuffer(integer: UInt32(reply.readableBytes))
            output.writeBuffer(&reply)
            context.channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(output)), promise: nil)
        }
    }

    private func answer(_ request: inout ByteBuffer) -> ByteBuffer {
        let type = request.readInteger(as: UInt8.self).flatMap(SFTPMessageType.init)
        // 握手时这个位置是协议版本，原样答复即可
        let id = request.readInteger(as: UInt32.self) ?? 0
        // 查看和打开时是路径，读取和关闭时是句柄。句柄直接用路径
        let path = request.readLengthPrefixedSlice(as: UInt32.self).map { String(buffer: $0) } ?? ""

        var reply = ByteBuffer()
        func begin(_ type: SFTPMessageType) { reply.writeMultipleIntegers(type.rawValue, id) }
        func string(_ bytes: some Collection<UInt8>) {
            reply.writeInteger(UInt32(bytes.count))
            reply.writeBytes(bytes)
        }
        func status(_ code: SFTPStatusCode) {
            begin(.status)
            reply.writeInteger(code.rawValue)
            // 说明文字和语言
            string([])
            string([])
        }

        switch (type, files[path]) {
        case (.initialize, _):
            begin(.version)
        case (.stat, let file?):
            begin(.attributes)
            reply.writeMultipleIntegers(SFTPFileAttributes.Flags.size.rawValue, UInt64(file.statedSize))
        case (.openFile, _?):
            begin(.handle)
            string(path.utf8)
        case (.read, let file?):
            let offset = Int(request.readInteger(as: UInt64.self) ?? 0)
            let length = Int(request.readInteger(as: UInt32.self) ?? 0)
            let piece = file.content.dropFirst(offset).prefix(min(length, Self.largestRead))
            if piece.isEmpty {
                status(.eof)
            } else {
                begin(.data)
                string(piece)
            }
        case (.closeFile, _?):
            status(.ok)
        case (_, nil):
            status(.noSuchFile)
        default:
            status(.unsupportedOperation)
        }
        return reply
    }
}
