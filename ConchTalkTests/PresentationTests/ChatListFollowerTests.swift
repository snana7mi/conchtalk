/// 文件说明：ChatListFollowerTests，检查聊天列表什么时候停在最新消息。
import Foundation
import SwiftUI
import Testing
@testable import ConchTalk

@Suite("聊天列表的跟随")
@MainActor
struct ChatListFollowerTests {
    /// 离末尾还有 `end` 时的滚动位置。
    private func position(contentHeight: CGFloat = 5000, end: CGFloat, visibleHeight: CGFloat = 700) -> ChatListFollower.Position {
        .init(offset: contentHeight - visibleHeight - end, contentHeight: contentHeight, visibleHeight: visibleHeight)
    }

    /// 列表的状态：是否跟随、滚到末尾几次。
    private final class List {
        let follower = ChatListFollower()
        var isFollowing = true
        /// 系统是否会自己停在末尾。
        var isHeld = false
        var scrolls = 0

        func update(_ position: ChatListFollower.Position) {
            follower.update(
                to: position,
                isFollowing: Binding { self.isFollowing } set: { self.isFollowing = $0 },
                isHeld: isHeld,
                scrollToEnd: { self.scrolls += 1 }
            )
        }
    }

    @Test("离末尾不远也算在末尾")
    func toleratesSmallDistance() {
        #expect(position(end: 0).isNearEnd)
        #expect(position(end: 99).isNearEnd)
        #expect(!position(end: 101).isNearEnd)
    }

    @Test("内容变高、可见区域变矮时，滚到末尾")
    func scrollsWhenResized() {
        let list = List()
        list.update(position(end: 0))
        list.update(position(contentHeight: 5400, end: 400))
        #expect(list.scrolls == 1)
        list.update(position(contentHeight: 5400, end: 0))
        list.update(position(contentHeight: 5400, end: 300, visibleHeight: 400))
        #expect(list.scrolls == 2)
        #expect(list.isFollowing)
    }

    @Test("系统自己会停在末尾时不插手，内容变矮时才滚")
    func leavesHeldListAlone() async throws {
        let list = List()
        list.isHeld = true
        list.update(position(end: 0))
        list.update(position(contentHeight: 5400, end: 400))
        list.update(position(contentHeight: 5400, end: 0))
        try await Task.sleep(for: .milliseconds(200))
        #expect(list.scrolls == 0)
        list.update(position(contentHeight: 5300, end: -100))
        #expect(list.scrolls == 1)
    }

    @Test("用户往上翻时停止跟随，翻回末尾后恢复")
    func followsUserScrolling() {
        let list = List()
        list.update(position(end: 0))
        list.follower.isUserScrolling = true
        list.update(position(end: 500))
        #expect(!list.isFollowing)
        list.follower.isUserScrolling = false
        list.update(position(contentHeight: 5400, end: 900))
        #expect(list.scrolls == 0)
        list.follower.isUserScrolling = true
        list.update(position(contentHeight: 5400, end: 0))
        #expect(list.isFollowing)
    }

    @Test("点状态栏回到顶部时，停止跟随")
    func stopsWhenScrolledToTopWithoutFinger() {
        let list = List()
        list.update(position(end: 0))
        list.update(position(end: 900))
        #expect(!list.isFollowing)
        list.update(position(contentHeight: 5400, end: 1700))
        #expect(list.scrolls == 0)
    }

    @Test("高度不再变化后再滚一次，并重新判断是否在末尾")
    func settlesAfterwards() async throws {
        let list = List()
        list.update(position(end: 60))
        try await waitUntil { list.scrolls == 1 }
        list.isFollowing = false
        list.update(position(contentHeight: 4950, end: 10))
        try await waitUntil { list.isFollowing }
        #expect(list.scrolls == 1)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
        #expect(condition())
    }
}
