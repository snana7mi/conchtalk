/// 文件说明：DirectModeColorsTests，测试直连模式下按背景深浅选择文字颜色。
import SwiftUI
import Testing
@testable import ConchTalk

@Suite("直连模式的颜色")
struct DirectModeColorsTests {
    @Test("背景偏深的代理才换成浅色的字", arguments: [
        (AgentType.grok, true), (.kilo, true), (.cursor, true),
        (.claude, false), (.codex, false), (.junie, false),
    ])
    func darkBackground(type: AgentType, isDark: Bool) {
        #expect(Theme.directMode(for: type).isDark == isDark)
    }

    @Test("深色模式下，标题栏和输入栏上太深的品牌色换成白色", arguments: [
        (AgentType.claude, true), (.codex, true), (.grok, true), (.junie, false),
    ])
    func barAccentColor(type: AgentType, isReplaced: Bool) {
        let colors = Theme.directMode(for: type)
        #expect(colors.barAccentColor(in: .light) == colors.accentColor)
        #expect(colors.barAccentColor(in: .dark) == (isReplaced ? .white : colors.accentColor))
    }
}
