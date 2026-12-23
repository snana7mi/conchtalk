/// 文件说明：ChatCardBackground，聊天列表里步骤、计划、思考这些卡片的底色。
import SwiftUI

extension EnvironmentValues {
    /// 背后是代理的品牌色，不是普通的聊天背景。
    @Entry var isOnBrandColor = false
}

extension View {
    /// 卡片的底色。直连时背景是代理的品牌色，橙、绿、红和灰色的字直接放在上面看不清，
    /// 所以垫一层深色，卡片里一律按深色模式显示。
    func chatCardBackground(_ color: Color) -> some View {
        modifier(ChatCardBackground(color: color))
    }
}

private struct ChatCardBackground: ViewModifier {
    let color: Color
    @Environment(\.isOnBrandColor) private var isOnBrandColor
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(isOnBrandColor ? Theme.directCardColor : color)
            .environment(\.colorScheme, isOnBrandColor ? .dark : colorScheme)
    }
}
