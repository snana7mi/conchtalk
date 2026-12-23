/// 文件说明：ChatWindow，在真实窗口里打开一个聊天，供测试检查列表的滚动位置。
import SwiftUI
import Testing
import UIKit
@testable import ConchTalk

@MainActor
final class ChatWindow {
    let model: ChatViewModel
    private let window: UIWindow

    /// 打开一个已经有 `count` 条消息的聊天，等列表停到最新消息。
    convenience init(messageCount count: Int) async throws {
        // 和真实的聊天一样，有长有短
        try await self.init(texts: (0..<count).map { String(repeating: "message \($0) ", count: 1 + $0 % 17 * 4) })
    }

    /// 打开一个已经有这些消息的聊天，等列表停到最新消息。
    init(texts: [String]) async throws {
        let store = try ChatViewModelTestSupport.makeInMemoryStore()
        let server = TestFixtures.makeServer()
        try await store.saveServer(server)
        for (index, text) in texts.enumerated() {
            try await store.addMessage(
                Message(role: index % 5 == 0 ? .user : .assistant, content: text, timestamp: Date(timeIntervalSince1970: Double(index))),
                toServer: server.id
            )
        }
        model = ChatViewModelTestSupport.makeViewModel(server: server, store: store)
        // 断开时多一条横幅，列表不在标题栏下面，和平时的布局不一样
        model.isConnected = true
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: NavigationStack { ChatView(viewModel: model) })
        window.isHidden = false
        // 打开时会连续滚几次，都结束后再开始检查
        try await waitUntilAtEnd()
        try await Task.sleep(for: .milliseconds(500))
    }

    func close() { window.isHidden = true }

    /// 聊天列表，即窗口里内容最高的滚动视图。
    var list: UIScrollView {
        get throws {
            func scrollViews(in view: UIView) -> [UIScrollView] {
                ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
            }
            return try #require(scrollViews(in: window).max { $0.contentSize.height < $1.contentSize.height })
        }
    }

    /// 最后一行下沿到可见区域下沿的距离，0 表示停在最新消息。
    var distanceFromEnd: CGFloat {
        get throws {
            let list = try list
            return list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height - list.contentOffset.y
        }
    }

    /// 屏幕上最高的一段空白。正常时只有消息之间的间距和气泡的内边距，列表停在没有内容的地方时是整个屏幕。
    var tallestGap: CGFloat {
        get throws {
            func layers(in layer: CALayer) -> [CALayer] { [layer] + (layer.sublayers ?? []).flatMap(layers) }
            let list = try list
            let visible = list.bounds.inset(by: list.adjustedContentInset)
            let drawn = layers(in: list.layer)
                .filter { $0 !== list.layer && $0.contents != nil && !$0.isHidden }
                .map { $0.convert($0.bounds, to: list.layer) }
                .filter { $0.intersects(visible) }
            var gap: CGFloat = 0, reached = visible.minY
            for frame in drawn.sorted(by: { $0.minY < $1.minY }) {
                gap = max(gap, frame.minY - reached)
                reached = max(reached, frame.maxY)
            }
            return max(gap, visible.maxY - reached)
        }
    }

    /// 列表里某一点画出来有多亮，0 是黑色，1 是白色。
    func brightness(at point: CGPoint) throws -> Double {
        let point = try list.convert(point, to: window)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let picture = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let image = try #require(picture.cgImage)
        let pixel = try #require(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        // CGContext 的原点在左下角
        let bottom = CGFloat(image.height) - 1 - point.y.rounded(.down)
        pixel.draw(image, in: CGRect(x: -point.x.rounded(.down), y: -bottom, width: CGFloat(image.width), height: CGFloat(image.height)))
        return Double(try #require(pixel.data).load(as: UInt8.self)) / 255
    }

    /// 等列表停到最新消息，最多等 `limit`。
    func waitUntilAtEnd(limit: Duration = .seconds(10)) async throws {
        let deadline = ContinuousClock.now + limit
        repeat {
            try await Task.sleep(for: .milliseconds(200))
            let list = try list
            if list.contentSize.height > list.bounds.height, try distanceFromEnd <= 1 { return }
        } while ContinuousClock.now < deadline
    }

    /// 像手指拖动一样翻动列表，`distance` 为负时往上翻。
    func scroll(by distance: CGFloat) async throws {
        let list = try list
        list.delegate?.scrollViewWillBeginDragging?(list)
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(20))
            list.contentOffset.y += distance / 10
        }
        list.delegate?.scrollViewDidEndDragging?(list, willDecelerate: false)
    }

    /// 键盘弹出或收起时，列表的可见区域变矮或恢复。
    func setKeyboardHeight(_ height: CGFloat) {
        window.rootViewController?.additionalSafeAreaInsets.bottom = height
    }
}
