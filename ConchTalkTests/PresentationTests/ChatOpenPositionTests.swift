/// 文件说明：ChatOpenPositionTests，检查打开聊天时停在最新消息。
import Testing
import SwiftUI
import UIKit
@testable import ConchTalk

@Suite("打开聊天的位置", .serialized)
@MainActor
struct ChatOpenPositionTests {
    @Test("历史再长，打开时也停在最新消息", arguments: [30, 250])
    func opensAtLatestMessage(count: Int) async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)
        for index in 0..<count {
            // 高度各不相同，列表才会先估错总高度
            let text = String(repeating: "message \(index) ", count: 1 + index % 17 * 4)
            try await store.addMessage(
                Message(role: index % 5 == 0 ? .user : .assistant, content: text, timestamp: Date(timeIntervalSince1970: Double(index))),
                toServer: server.id
            )
        }
        let model = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: NavigationStack { ChatView(viewModel: model) })
        window.isHidden = false
        defer { window.isHidden = true }

        var distance = CGFloat.infinity
        let deadline = ContinuousClock.now + .seconds(10)
        while distance > 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(400))
            guard let list = scrollViews(in: window).max(by: { $0.contentSize.height < $1.contentSize.height }),
                  list.contentSize.height > window.bounds.height else { continue }
            distance = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height - list.contentOffset.y
        }
        #expect(distance <= 1)
        #expect(model.messages.count == min(count, 100), "没有往上翻，不应加载更早的消息")
    }

    private func scrollViews(in view: UIView) -> [UIScrollView] {
        ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
    }
}
