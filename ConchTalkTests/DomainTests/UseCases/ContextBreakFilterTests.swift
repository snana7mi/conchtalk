/// 文件说明：ContextBreakFilterTests，验证 ExecuteNaturalLanguageCommandUseCase 的上下文断点过滤逻辑。
import Foundation
import Testing
@testable import ConchTalk

@Suite("Context Break Filter")
struct ContextBreakFilterTests {

    // MARK: - currentContext

    @Test("有 contextBreak 时只返回断点之后的消息")
    func filterMessagesAfterContextBreak() {
        let oldMsg = TestFixtures.makeMessage(role: .user, content: "old message")
        let breakMsg = TestFixtures.makeMessage(role: .system, content: "", systemMessageType: .contextBreak)
        let newMsg = TestFixtures.makeMessage(role: .user, content: "new message")
        let messages = [oldMsg, breakMsg, newMsg]

        let result = ExecuteNaturalLanguageCommandUseCase.currentContext(in: messages)

        #expect(result.count == 1)
        #expect(result[0].content == "new message")
    }

    @Test("无 contextBreak 时返回全部消息")
    func noContextBreak_returnsAll() {
        let msg1 = TestFixtures.makeMessage(role: .user, content: "first")
        let msg2 = TestFixtures.makeMessage(role: .assistant, content: "second")
        let messages = [msg1, msg2]

        let result = ExecuteNaturalLanguageCommandUseCase.currentContext(in: messages)

        #expect(result.count == 2)
        #expect(result[0].content == "first")
        #expect(result[1].content == "second")
    }

    @Test("多个 contextBreak 时使用最后一个")
    func multipleBreaks_usesLastOne() {
        let oldMsg = TestFixtures.makeMessage(role: .user, content: "old")
        let break1 = TestFixtures.makeMessage(role: .system, content: "", systemMessageType: .contextBreak)
        let middleMsg = TestFixtures.makeMessage(role: .user, content: "middle")
        let break2 = TestFixtures.makeMessage(role: .system, content: "", systemMessageType: .contextBreak)
        let newMsg = TestFixtures.makeMessage(role: .user, content: "new")
        let messages = [oldMsg, break1, middleMsg, break2, newMsg]

        let result = ExecuteNaturalLanguageCommandUseCase.currentContext(in: messages)

        #expect(result.count == 1)
        #expect(result[0].content == "new")
    }

    @Test("压缩过的对话从最后一份交接说明开始；之后又清理过的，从清理处开始")
    func startsAtLastHandoffNote() {
        let note = Message(role: .system, content: "\(Message.handoffNoteHeading)\nGoal: x", systemMessageType: .aiContext)
        let otherContext = Message(role: .system, content: "Agent finished", systemMessageType: .aiContext)
        let contextBreak = Message(role: .system, content: "", systemMessageType: .contextBreak)
        let new = Message(role: .user, content: "new")
        let old = Message(role: .user, content: "old")
        func context(_ messages: Message...) -> [UUID] { ExecuteNaturalLanguageCommandUseCase.currentContext(in: messages).map(\.id) }

        #expect(context(old, note, otherContext, new) == [note.id, otherContext.id, new.id])
        #expect(context(old, contextBreak, old, note, new) == [note.id, new.id])
        #expect(context(old, note, old, contextBreak, new) == [new.id])
    }

    @Test("contextBreak 在末尾时返回空数组")
    func breakAtEnd_returnsEmpty() {
        let msg = TestFixtures.makeMessage(role: .user, content: "hello")
        let breakMsg = TestFixtures.makeMessage(role: .system, content: "", systemMessageType: .contextBreak)
        let messages = [msg, breakMsg]

        let result = ExecuteNaturalLanguageCommandUseCase.currentContext(in: messages)

        #expect(result.isEmpty)
    }
}
