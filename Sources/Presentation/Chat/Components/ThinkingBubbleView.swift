/// 文件说明：ThinkingBubbleView，负责聊天模块的界面展示与交互流程。
import SwiftUI

/// ThinkingBubbleView：负责界面渲染与用户交互响应。
struct ThinkingBubbleView: View {
    let reasoningContent: String
    let isLiveStreaming: Bool
    /// 工具步骤前的思考：和步骤对齐，只占一小行，不打断步骤列表。
    var isCompact = false
    /// 用户点了展开或收起。
    var onToggle: () -> Void = {}

    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Header
            Button {
                onToggle()
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "brain")
                        .foregroundStyle(.purple)
                        .font(.caption)

                    Text(isLiveStreaming
                        ? String(localized: "Thinking", bundle: LanguageSettings.currentBundle)
                        : String(localized: "Thought process", bundle: LanguageSettings.currentBundle))
                        .font(isCompact ? .caption : .callout)
                        .foregroundStyle(isCompact ? .secondary : .primary)

                    if isLiveStreaming {
                        PulsingDot()
                    }

                    if !isCompact { Spacer() }

                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())

            if isExpanded {
                Text(reasoningContent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, isCompact ? 10 : Theme.bubblePadding)
        .padding(.vertical, isCompact ? 4 : Theme.bubblePadding)
        .chatCardBackground(isCompact && !isExpanded ? .clear : Theme.reasoningBubbleColor)
        .clipShape(RoundedRectangle(cornerRadius: Theme.bubbleCornerRadius))
        .onChange(of: isLiveStreaming) { oldValue, newValue in
            if !oldValue && newValue {
                // Started streaming -> expand
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded = true
                }
            } else if oldValue && !newValue {
                // Stopped streaming -> collapse after short delay
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(500))
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isExpanded = false
                    }
                }
            }
        }
        .onAppear {
            if isLiveStreaming {
                isExpanded = true
            }
        }
    }
}

// MARK: - Pulsing Dot Indicator

/// PulsingDot：UI 层组件，承载展示与交互职责。
private struct PulsingDot: View {
    @State private var isAnimating = false

    var body: some View {
        Circle()
            .fill(Color.purple)
            .frame(width: 6, height: 6)
            .opacity(isAnimating ? 0.3 : 1.0)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) {
                    isAnimating = true
                }
            }
    }
}
