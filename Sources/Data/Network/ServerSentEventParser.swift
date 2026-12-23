/// 文件说明：ServerSentEventParser，从字节流中拼出 AI 服务的流式事件。
import Foundation

/// ServerSentEvent：一条流式事件。
nonisolated struct ServerSentEvent {
    let name: String?
    let json: [String: Any]

    /// Chat Completions 用 `data: [DONE]` 表示结束。
    static let doneMarker = "[DONE]"
}

/// ServerSentEventParser：
/// 自己按换行符分行。`AsyncBytes.lines` 会把 JSON 字符串里的 U+2028、U+0085 也当成换行，那一段内容就丢了。
nonisolated struct ServerSentEventParser {
    private var line: [UInt8] = []
    private var name: String?
    /// 还不是完整 JSON 的数据行。
    private var pending = Data()

    /// 收下一个字节，凑成一条事件时返回它。
    mutating func consume(_ byte: UInt8) -> ServerSentEvent? {
        guard byte == UInt8(ascii: "\n") else {
            line.append(byte)
            return nil
        }
        return consumeLine()
    }

    /// 字节流结束，最后一行可能没有换行符。
    mutating func finish() -> ServerSentEvent? {
        consumeLine()
    }

    private mutating func consumeLine() -> ServerSentEvent? {
        defer { line.removeAll(keepingCapacity: true) }
        if line.last == UInt8(ascii: "\r") { line.removeLast() }
        // 有的中转服务出错时，或者不支持流式时，直接返回一个 JSON 对象
        if line.first == UInt8(ascii: "{") {
            return (try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]).map { ServerSentEvent(name: nil, json: $0) }
        }
        guard let colon = line.firstIndex(of: UInt8(ascii: ":")) else {
            // 空行表示一条事件结束
            if line.isEmpty { (name, pending) = (nil, Data()) }
            return nil
        }
        var value = line[(colon + 1)...]
        if value.first == UInt8(ascii: " ") { value = value.dropFirst() }

        switch String(decoding: line[..<colon], as: UTF8.self) {
        case "event":
            name = String(decoding: value, as: UTF8.self)
            return nil
        case "data":
            if value.elementsEqual(ServerSentEvent.doneMarker.utf8) {
                return ServerSentEvent(name: ServerSentEvent.doneMarker, json: [:])
            }
            if !pending.isEmpty { pending.append(UInt8(ascii: "\n")) }
            pending.append(contentsOf: value)
            guard let json = try? JSONSerialization.jsonObject(with: pending) as? [String: Any] else { return nil }
            defer { (name, pending) = (nil, Data()) }
            return ServerSentEvent(name: name, json: json)
        default:
            return nil
        }
    }
}
