/// 文件说明：SSHProcessTransportTests，验证通用 SSH 进程行传输的基本行为。

import Testing
@testable import ConchTalk

@Suite("SSHProcessTransport")
struct SSHProcessTransportTests {
    @Test("行缓冲正确分割完整行")
    func lineBufferingSplitsCompleteLines() {
        var buffer = LineBuffer()
        let lines1 = buffer.append("{\"type\":\"system\"}\n{\"type\":\"keep".utf8)
        #expect(lines1 == ["{\"type\":\"system\"}"])

        let lines2 = buffer.append("_alive\"}\n".utf8)
        #expect(lines2 == ["{\"type\":\"keep_alive\"}"])
    }

    @Test("行缓冲剥离 PTY 的 CR")
    func lineBufferStripsCR() {
        var buffer = LineBuffer()
        let lines = buffer.append("{\"type\":\"test\"}\r\n".utf8)
        #expect(lines == ["{\"type\":\"test\"}"])
    }

    @Test("空行被跳过")
    func lineBufferSkipsEmptyLines() {
        var buffer = LineBuffer()
        let lines = buffer.append("\n\n{\"type\":\"test\"}\n\n".utf8)
        #expect(lines == ["{\"type\":\"test\"}"])
    }

    @Test("一行中文在任何位置断开，都能完整拼回来")
    func lineBufferRejoinsSplitCharacters() {
        let line = "{\"text\":\"检查配置🙂\"}"
        let bytes = Array("\(line)\r\n".utf8)
        for cut in 0...bytes.count {
            var buffer = LineBuffer()
            #expect(buffer.append(bytes[..<cut]) + buffer.append(bytes[cut...]) == [line], "断开位置 \(cut)")
            #expect(!buffer.hasRemainder)
        }
    }
}
