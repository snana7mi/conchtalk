/// 文件说明：CommandOutputBuffer，收集远端命令的输出，并限制占用的内存。
import Foundation

/// CommandOutputBuffer：
/// 开头和结尾各保留一段，中间过长的部分丢弃，`cat` 一个大文件也不会占满手机内存。
nonisolated struct CommandOutputBuffer: Sendable {
    static let headLimit = 64 * 1024
    static let tailLimit = 192 * 1024
    /// 实时显示只需要最后一小段。
    static let recentLimit = 8 * 1024

    private var head: [UInt8] = []
    private var tail: [UInt8] = []
    private(set) var byteCount = 0

    mutating func append(_ bytes: some Collection<UInt8>) {
        byteCount += bytes.count
        let toHead = min(bytes.count, Self.headLimit - head.count)
        head.append(contentsOf: bytes.prefix(toHead))
        tail.append(contentsOf: bytes.dropFirst(toHead))
        // 攒够两倍再裁，避免每来一小块就搬动整段数据
        if tail.count > 2 * Self.tailLimit {
            tail.removeFirst(tail.count - Self.tailLimit)
        }
    }

    /// 完整输出；中间有省略时注明省略了多少字节。
    var text: String {
        let kept = tail.suffix(Self.tailLimit)
        let omitted = byteCount - head.count - kept.count
        guard omitted > 0 else { return String(decoding: head + kept, as: UTF8.self) }
        return Self.decodeWholeCharacters(head)
            + "\n… [\(omitted) bytes omitted] …\n"
            + Self.decodeWholeCharacters(kept)
    }

    /// 最近的一小段输出，供执行过程中实时显示。
    var recentText: String {
        let kept = tail.count >= Self.recentLimit
            ? tail.suffix(Self.recentLimit)
            : (head + tail).suffix(Self.recentLimit)
        return Self.decodeWholeCharacters(kept)
    }

    /// 截断点可能落在一个多字节字符中间，去掉两端不完整的字节，避免出现乱码。
    /// 中间不合法的字节换成 U+FFFD，不影响其余内容。
    static func decodeWholeCharacters(_ bytes: some BidirectionalCollection<UInt8>) -> String {
        var slice = bytes.drop { $0 & 0xC0 == 0x80 }
        if let lead = slice.lastIndex(where: { $0 & 0xC0 != 0x80 }) {
            let length = switch slice[lead] {
            case 0xC0..<0xE0: 2
            case 0xE0..<0xF0: 3
            case 0xF0...: 4
            default: 1
            }
            if slice.distance(from: lead, to: slice.endIndex) < length { slice = slice[..<lead] }
        }
        return String(decoding: slice, as: UTF8.self)
    }
}
