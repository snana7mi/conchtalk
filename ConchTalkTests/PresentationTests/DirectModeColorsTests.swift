/// 文件说明：DirectModeColorsTests，测试直连模式下的颜色在代理的品牌色背景上看得清。
import SwiftUI
import Testing
import UIKit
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

    @Test("卡片里用到的颜色，在每个代理的背景上都看得清", arguments: AgentType.allCases)
    func colorsOnCard(type: AgentType) {
        var environment = EnvironmentValues()
        environment.colorScheme = .dark
        let layer = Theme.directCardColor.resolve(in: environment)
        for color in Theme.directMode(for: type).agentAvatarGradient {
            let brand = color.resolve(in: environment)
            func covered(_ part: KeyPath<Color.Resolved, Float>) -> Float {
                brand[keyPath: part] * (1 - layer.opacity) + layer[keyPath: part] * layer.opacity
            }
            let card = Color.Resolved(red: covered(\.red), green: covered(\.green), blue: covered(\.blue))
            for text in [Color.orange, .green, .red, .blue, .purple] {
                #expect(contrast(text, on: card, in: environment) >= 3, "\(text)")
            }
        }
    }

    @Test("直连后，聊天里的步骤卡片换成深色底")
    @MainActor
    func darkCardInDirectMode() async throws {
        let chat = try await ChatWindow(messageCount: 30)
        defer { chat.close() }
        let call = ToolCall(id: "1", toolName: "execute", argumentsJSON: Data(#"{"command":"uptime"}"#.utf8), explanation: "")
        await chat.model.handleDirectSessionEvent(.turnReady([Message(role: .command, content: "", toolCall: call)]))
        chat.model.directSessionCoordinator = DirectSessionCoordinator(
            sessionFactory: makeCoordinatorSessionFactory([.success(displayName: "Claude Code")], probes: SessionProbePool())
        )
        await chat.model.directSessionCoordinator.connect(
            agent: ConchTalk.AgentInfo(type: .claude, path: "/usr/bin/claude", version: nil), cwd: "/tmp"
        )
        // 等背景淡入、列表停下
        try await Task.sleep(for: .seconds(1))
        try await chat.waitUntilAtEnd()
        let list = try chat.list
        let end = list.contentSize.height - 8
        // 卡片下沿以内 5 点是内边距，没有字；再往下 4 点是背景
        #expect(try chat.brightness(at: CGPoint(x: list.bounds.midX, y: end - 5)) < 0.3)
        #expect(try chat.brightness(at: CGPoint(x: list.bounds.midX, y: end + 4)) > 0.4)
    }

    private func contrast(_ color: Color, on card: Color.Resolved, in environment: EnvironmentValues) -> Float {
        func luminance(_ color: Color.Resolved) -> Float {
            0.2126 * color.linearRed + 0.7152 * color.linearGreen + 0.0722 * color.linearBlue
        }
        let pair = [luminance(color.resolve(in: environment)), luminance(card)].sorted()
        return (pair[1] + 0.05) / (pair[0] + 0.05)
    }
}
