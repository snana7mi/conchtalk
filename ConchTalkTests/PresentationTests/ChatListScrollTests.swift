/// 文件说明：ChatListScrollTests，在真实窗口里检查聊天列表的滚动位置。
import Foundation
import Testing
import UIKit
@testable import ConchTalk

@Suite("聊天列表的滚动位置", .serialized)
@MainActor
struct ChatListScrollTests {
    private let longAnswer = (1...60).map { "Line \($0) of a long answer" }.joined(separator: "\n\n")

    @Test("发出消息后，列表不往左偏")
    func keepsSideMargin() async throws {
        let chat = try await ChatWindow(messageCount: 30)
        defer { chat.close() }
        await chat.model.handleDirectSessionEvent(.messageReady(Message(role: .user, content: "hello")))
        try await chat.waitUntilAtEnd()
        let list = try chat.list
        #expect(list.contentOffset.x == -list.adjustedContentInset.left)
        #expect(try chat.distanceFromEnd <= 1)
    }

    @Test("一次出现很长的回答，也停在最后一行")
    func followsTallAnswer() async throws {
        let chat = try await ChatWindow(messageCount: 30)
        defer { chat.close() }
        await chat.model.handleDirectSessionEvent(.messageReady(Message(role: .user, content: "hello")))
        await chat.model.handleDirectSessionEvent(.lifecycleChanged(.executing))
        try await Task.sleep(for: .seconds(1))
        await chat.model.handleDirectSessionEvent(.turnReady([Message(role: .assistant, content: longAnswer)]))
        await chat.model.handleDirectSessionEvent(.lifecycleChanged(.connected))
        try await chat.waitUntilAtEnd()
        #expect(try chat.distanceFromEnd <= 1)
    }

    @Test("往上翻过又回到末尾后，新的回答仍然停在最后一行")
    func followsAgainAfterReturningToEnd() async throws {
        let chat = try await ChatWindow(messageCount: 30)
        defer { chat.close() }
        try await chat.scroll(by: -300)
        try await chat.scroll(by: 300)
        try await Task.sleep(for: .milliseconds(300))
        await chat.model.handleDirectSessionEvent(.turnReady([Message(role: .assistant, content: longAnswer)]))
        try await chat.waitUntilAtEnd()
        #expect(try chat.distanceFromEnd <= 1)
    }

    @Test("往上翻着的时候，新内容不会把列表拉走")
    func staysWhereTheUserScrolled() async throws {
        let chat = try await ChatWindow(messageCount: 30)
        defer { chat.close() }
        let list = try chat.list
        try await chat.scroll(by: -600)
        try await Task.sleep(for: .milliseconds(500))
        let before = list.contentOffset.y
        await chat.model.handleDirectSessionEvent(.lifecycleChanged(.executing))
        try await answer(in: chat)
        await chat.model.handleDirectSessionEvent(.turnReady([Message(role: .assistant, content: longAnswer)]))
        try await Task.sleep(for: .milliseconds(500))
        #expect(abs(list.contentOffset.y - before) <= 1)
    }

    @Test("AI 正在回答时回到顶部，列表停在那里不动")
    func staysAtTopWhileAnswering() async throws {
        let chat = try await ChatWindow(messageCount: 30)
        defer { chat.close() }
        let list = try chat.list
        await chat.model.handleDirectSessionEvent(.lifecycleChanged(.executing))
        try await answer(in: chat)
        // 和点状态栏一样，不是手指拖动，列表自己滚到顶部
        list.setContentOffset(CGPoint(x: 0, y: -list.adjustedContentInset.top), animated: true)
        try await Task.sleep(for: .milliseconds(50))
        try await answer(in: chat)
        let before = list.contentOffset.y
        try await answer(in: chat)
        #expect(abs(list.contentOffset.y - before) <= 1)
        #expect(try chat.distanceFromEnd > list.bounds.height)
    }

    /// AI 边想边写，持续一秒。
    private func answer(in chat: ChatWindow) async throws {
        for part in 0..<20 {
            await chat.model.handleDirectSessionEvent(.streamUpdate(.text("Part \(part) of an answer\n\n")))
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test("到了顶部补上更早的消息，正在看的那条不动", arguments: [false, true])
    func staysWhenOlderMessagesAppear(afterTappingStatusBar: Bool) async throws {
        let chat = try await ChatWindow(messageCount: 250)
        defer { chat.close() }
        let list = try chat.list
        // 先补已经读取的，第三次要等数据库
        for _ in 0..<3 {
            let height = list.contentSize.height
            if afterTappingStatusBar {
                list.setContentOffset(CGPoint(x: 0, y: -list.adjustedContentInset.top), animated: true)
                try await waitForOlderMessages(above: height, in: chat)
            } else {
                try await scrollToOlderMessages(in: chat)
            }
            // 原来的第一条仍在屏幕顶部附近，新内容都加在它上面
            #expect(abs(try chat.distanceFromEnd - (height - list.bounds.inset(by: list.adjustedContentInset).height)) < 200)
            #expect(try chat.tallestGap < 60)
        }
        #expect(chat.model.messages.count == 200)
    }

    @Test("翻到更早的消息再回到末尾，新消息出现在最后一行")
    func showsNewMessageAfterOlderOnes() async throws {
        let chat = try await ChatWindow(messageCount: 250)
        defer { chat.close() }
        let list = try chat.list
        try await scrollToOlderMessages(in: chat)
        let height = list.contentSize.height
        while case let distance = try chat.distanceFromEnd, distance > 1 { try await chat.scroll(by: min(distance, 4000)) }
        try await Task.sleep(for: .milliseconds(300))
        await chat.model.handleDirectSessionEvent(.messageReady(Message(role: .user, content: "hello")))
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(16))
            #expect(try chat.distanceFromEnd <= 1)
            #expect(try chat.tallestGap < 60)
        }
        #expect(list.contentSize.height < height, "回到末尾后只画最新的一页")
    }

    /// 用手指翻到顶，等更早的消息补上来。
    private func scrollToOlderMessages(in chat: ChatWindow) async throws {
        let list = try chat.list
        let height = list.contentSize.height
        while case let room = list.contentOffset.y + list.adjustedContentInset.top, room > 1, list.contentSize.height == height {
            try await chat.scroll(by: -min(room, 1000))
        }
        try await waitForOlderMessages(above: height, in: chat)
    }

    /// 等列表比 `height` 高，并且停下来，最多等 5 秒。
    private func waitForOlderMessages(above height: CGFloat, in chat: ChatWindow) async throws {
        let list = try chat.list
        let deadline = ContinuousClock.now + .seconds(5)
        while list.contentSize.height <= height, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        try #require(list.contentSize.height > height, "没有补上更早的消息")
        try await Task.sleep(for: .milliseconds(500))
    }

    @Test("键盘弹出和收起后，仍然停在最新消息")
    func staysAtEndWithKeyboard() async throws {
        let chat = try await ChatWindow(messageCount: 30)
        defer { chat.close() }
        chat.setKeyboardHeight(320)
        try await chat.waitUntilAtEnd()
        #expect(try chat.distanceFromEnd <= 1)
        chat.setKeyboardHeight(0)
        try await chat.waitUntilAtEnd()
        #expect(try chat.distanceFromEnd <= 1)
    }
}
