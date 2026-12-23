/// 文件说明：LineBuffer，把 SSH 通道分批送来的字节拼成完整的行。
import Foundation

/// LineBuffer：
/// 一批数据可能在任何位置断开，包括一个汉字的中间。所以先攒字节，收齐一行再转成文字。
nonisolated struct LineBuffer: Sendable {
    private var partial: [UInt8] = []

    /// 收下一批字节，返回其中完整的行（不含换行符，跳过空行）。不完整的尾部保留到下次调用。
    mutating func append(_ bytes: some Collection<UInt8>) -> [String] {
        var lines: [String] = []
        var rest = bytes[...]
        while let newline = rest.firstIndex(of: UInt8(ascii: "\n")) {
            partial.append(contentsOf: rest[..<newline])
            rest = rest[rest.index(after: newline)...]
            // 剥离 PTY 的 \r
            partial.removeAll { $0 == UInt8(ascii: "\r") }
            if !partial.isEmpty { lines.append(String(decoding: partial, as: UTF8.self)) }
            partial.removeAll(keepingCapacity: true)
        }
        partial.append(contentsOf: rest)
        return lines
    }

    /// 是否有未处理的残留数据。
    var hasRemainder: Bool { !partial.isEmpty }
}
