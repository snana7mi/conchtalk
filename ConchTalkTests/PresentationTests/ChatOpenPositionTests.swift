/// 文件说明：ChatOpenPositionTests，检查打开聊天时停在最新消息。
import Foundation
import Testing
@testable import ConchTalk

@Suite("打开聊天的位置", .serialized)
@MainActor
struct ChatOpenPositionTests {
    @Test("历史再长，打开时也停在最新消息", arguments: [30, 250])
    func opensAtLatestMessage(count: Int) async throws {
        let chat = try await ChatWindow(messageCount: count)
        defer { chat.close() }
        #expect(try chat.distanceFromEnd <= 1)
        #expect(chat.model.messages.count == min(count, 100), "没有往上翻，不应加载更早的消息")
    }

    @Test("各条消息的高度相差很大时，打开也看得到最新消息", arguments: [true, false])
    func showsLatestMessage(startsWithLongOnes: Bool) async throws {
        let long = (1...90).map { "Line \($0) of a long answer that is written slowly." }.joined(separator: "\n\n")
        let short = (0..<80).map { "short \($0)" }
        let chat = try await ChatWindow(
            texts: startsWithLongOnes
                ? [long, long, long] + short
                : short + (0..<5).flatMap { [long, "reply \($0)"] } + (0..<6).map { "end \($0)" }
        )
        defer { chat.close() }
        #expect(try chat.distanceFromEnd <= 1)
        #expect(try chat.tallestGap < 60)
    }
}
