/// 文件说明：MessageBubbleView，负责聊天模块的界面展示与交互流程。
import SwiftUI

/// MessageBubbleView：负责界面渲染与用户交互响应。
struct MessageBubbleView: View {
    let message: Message
    var liveContentText: String? = nil
    var activeSteps: [ActiveToolStep] = []
    var isRetrying: Bool = false
    var agentStreamEvents: [AgentStreamEvent] = []
    var isAgentExecuting: Bool = false
    var serverIconImage: Image? = nil
    var agentType: AgentType? = nil
    var modeColors: Theme.ModeColors = Theme.normalMode
    var presentationState: DirectModePresentationState? = nil
    /// 接在同一方的话或步骤后面时为 false。正式的回复总是显示头像。
    var showsAvatar: Bool = true
    /// 点按已结束的工具步骤时打开详情。
    var onOpenStep: ((ToolStep) -> Void)? = nil
    /// 点击服务器头像的回调
    var onServerAvatarTap: (() -> Void)? = nil
    /// ask_user 问题卡片的选项点选回调（仅最新且可回答的问题传入）。
    var onAnswerQuestion: ((String) -> Void)? = nil
    @State private var skillLoadedVisible = false

    var body: some View {
        switch message.role {
        case .user:
            userBubble
        case .assistant:
            if message.isLoading, agentStreamEvents.isEmpty, !stepsInProgress.isEmpty {
                activeStepsBubble
            } else {
                assistantBubble
            }
        case .command:
            commandBubble
        case .system:
            systemBubble
        }
    }

    // MARK: - Avatar

    /// 服务器头像（图片）
    @ViewBuilder
    private var serverAvatar: some View {
        Button {
            onServerAvatarTap?()
        } label: {
            if let img = serverIconImage {
                img
                    .resizable()
                    .scaledToFill()
                    .frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                Image(systemName: "server.rack")
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary)
                    .frame(width: 40, height: 40)
                    .background(Color.secondary.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
        .buttonStyle(.plain)
    }

    /// 本地用户消息使用固定图标，不依赖账号或个人资料。
    private var userAvatar: some View {
        Image(systemName: "person.fill")
            .font(.system(size: 18))
            .foregroundStyle(.white)
            .frame(width: 40, height: 40)
            .background(Color.blue)
            .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    /// 根据消息来源选择头像：直连模式用品牌 Logo，正常模式用服务器图标。
    @ViewBuilder
    private var contextualAvatar: some View {
        if case .directAgent(let name) = message.source,
           let resolvedType = agentType ?? AgentType.from(displayName: name) {
            AgentLogoProvider.logo(for: resolvedType)
        } else {
            serverAvatar
        }
    }

    @ViewBuilder
    private func avatar(isVisible: Bool) -> some View {
        if isVisible {
            contextualAvatar
        } else {
            Color.clear.frame(width: 40, height: 0)
        }
    }

    /// 还没有内容，只显示加载动画或重试提示。
    private var isWaiting: Bool {
        message.isLoading && agentStreamEvents.isEmpty && (liveContentText ?? "").isEmpty
    }

    // MARK: - User Message (right-aligned, blue)
    private var userBubble: some View {
        HStack(alignment: .top, spacing: 8) {
            Spacer(minLength: 60)
            Text(message.content)
                .foregroundStyle(.white)
                .textSelection(.enabled)
                .padding(Theme.bubblePadding)
                .background(modeColors.userBubbleColor)
                .overlay {
                    if isDirectStyled {
                        RoundedRectangle(cornerRadius: Theme.bubbleCornerRadius)
                            .stroke(modeColors.accentColor.opacity(0.35), lineWidth: 1)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: Theme.bubbleCornerRadius))
                .shadow(color: bubbleShadowColor, radius: isDirectStyled ? 10 : 0, y: 4)
            userAvatar
        }
    }

    // MARK: - Assistant Message (left-aligned, gray)
    private var assistantBubble: some View {
        HStack(alignment: .top, spacing: 8) {
            avatar(isVisible: showsAvatar || !isWaiting)
            VStack(alignment: .leading, spacing: 6) {
                if let directAgentLabel {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.horizontal.circle.fill")
                        Text(directAgentLabel)
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(agentAccentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(agentAccentColor.opacity(0.12))
                    .clipShape(Capsule())
                }

                if message.isLoading {
                    // Streaming state: thinking bubble shown separately in ChatView
                    if !agentStreamEvents.isEmpty {
                        // 编码代理模式：渲染结构化卡片
                        AgentStreamView(
                            events: agentStreamEvents,
                            isExecuting: isAgentExecuting,
                            accentColor: agentAccentColor,
                            onOpenStep: onOpenStep
                        )
                    } else if let content = liveContentText, !content.isEmpty {
                        // 流式输出使用 Text，避免逐字重解析 markdown 的性能问题
                        Text(content)
                            .font(Theme.messageFont)
                            .foregroundStyle(modeColors.bubbleTextColor)
                            .textSelection(.enabled)
                            .padding(Theme.bubblePadding)
                            .background(modeColors.agentBubbleColor)
                            .overlay { assistantBubbleOutline }
                            .clipShape(RoundedRectangle(cornerRadius: Theme.bubbleCornerRadius))
                    } else if isRetrying {
                        Label(
                            String(localized: "Connection problem, retrying…", bundle: LanguageSettings.currentBundle),
                            systemImage: "arrow.clockwise"
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(Theme.bubblePadding)
                        .background(modeColors.agentBubbleColor)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.bubbleCornerRadius))
                    } else {
                        loadingDots
                    }
                } else {
                    // Persisted message: 使用自定义 MarkdownContentView 渲染
                    MarkdownContentView(content: message.content)
                        .foregroundStyle(modeColors.bubbleTextColor)
                        .padding(Theme.bubblePadding)
                        .background(modeColors.agentBubbleColor)
                        .overlay { assistantBubbleOutline }
                        .clipShape(RoundedRectangle(cornerRadius: Theme.bubbleCornerRadius))
                }
            }
            .shadow(color: bubbleShadowColor, radius: isDirectStyled ? 12 : 0, y: 4)
            // 步骤卡片和保存后的一样宽，右边不留空
            if agentStreamEvents.isEmpty { Spacer(minLength: 28) }
        }
    }

    private var loadingDots: some View {
        HStack(spacing: 4) {
            ForEach(0..<3) { i in
                Circle()
                    .fill(Color.secondary.opacity(0.3))
                    .frame(width: 8, height: 8)
                    .scaleEffect(message.isLoading ? 1.0 : 0.5)
                    .animation(
                        .easeInOut(duration: 0.6)
                            .repeatForever()
                            .delay(Double(i) * 0.2),
                        value: message.isLoading
                    )
            }
        }
        .padding(Theme.bubblePadding)
        .background(modeColors.agentBubbleColor)
        .overlay { assistantBubbleOutline }
        .clipShape(RoundedRectangle(cornerRadius: Theme.bubbleCornerRadius))
    }

    // MARK: - 工具步骤

    private var commandBubble: some View {
        stepRow {
            if let toolCall = message.toolCall, let plan = AgentPlanUpdate.from(toolCall: toolCall) {
                PlanChecklistView(entries: plan.entries, note: plan.explanation, compact: false)
            } else if let toolCall = message.toolCall, let question = UserQuestion.from(toolCall: toolCall) {
                UserQuestionCardView(question: question, onSelect: onAnswerQuestion)
            } else if message.toolCall != nil {
                SavedStepRow(message: message, onOpen: onOpenStep).equatable()
            } else {
                Text(message.content)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// 计划清单和问题有自己的卡片，不在进行中的步骤里重复显示。
    private var stepsInProgress: [ActiveToolStep] {
        activeSteps.filter { $0.call.toolName != UpdatePlanTool.toolName && $0.call.toolName != AskUserTool.toolName }
    }

    /// 已经开始的步骤全部显示，排队的只显示前几个。
    private var activeStepsBubble: some View {
        let queued = stepsInProgress.filter { $0.phase == .waiting }
        // 只多出一个时直接显示，提示本身也占一行
        let hidden = Set(queued.dropFirst(queued.count == 4 ? 4 : 3).map(\.id))
        return stepRow {
            VStack(alignment: .leading, spacing: Theme.messageSpacing) {
                ForEach(stepsInProgress.filter { !hidden.contains($0.id) }) { ToolStepView(step: ToolStep($0)) }
                if !hidden.isEmpty {
                    Text(String(localized: "\(hidden.count) more steps queued", bundle: LanguageSettings.currentBundle))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 10)
                }
            }
        }
    }

    private func stepRow(@ViewBuilder content: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 8) {
            avatar(isVisible: showsAvatar)
            content()
        }
    }

    // MARK: - System Message (centered, with icon/color by type)
    @ViewBuilder
    private var systemBubble: some View {
        if message.systemMessageType == .commandDenied, message.toolCall != nil {
            commandBubble
        } else if message.systemMessageType == .skillLoaded {
            skillLoadedBubble
        } else {
            HStack(spacing: 4) {
                if let icon = systemMessageIcon {
                    Image(systemName: icon)
                        .font(Theme.captionFont)
                        .foregroundStyle(systemMessageColor)
                }
                Text(message.content)
                    .font(Theme.captionFont)
                    .foregroundStyle(systemMessageColor)
            }
            .multilineTextAlignment(.center)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Skill Loaded Bubble (centered, fade-in)
    private var skillLoadedBubble: some View {
        HStack(spacing: 4) {
            Image(systemName: "wand.and.stars")
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
            Text(String(localized: "Loaded skill: \(message.content)", bundle: LanguageSettings.currentBundle))
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .opacity(skillLoadedVisible ? 1 : 0)
        .onAppear {
            let isNew = Date().timeIntervalSince(message.timestamp) < 2
            if isNew {
                withAnimation(.easeIn(duration: 0.5)) {
                    skillLoadedVisible = true
                }
            } else {
                skillLoadedVisible = true
            }
        }
    }

    /// 根据 `systemMessageType` 返回对应图标名称。
    private var systemMessageIcon: String? {
        switch message.systemMessageType {
        case .connected:       "bolt.fill"
        case .disconnected:    "bolt.slash"
        case .connectionLost:  "wifi.exclamationmark"
        case .reconnected:     "arrow.triangle.2.circlepath"
        case .connectionFailed: "exclamationmark.triangle"
        case .error:           "xmark.circle"
        case .info:            "info.circle"
        case .commandDenied:   "xmark.circle.fill"
        case .skillLoaded:     "wand.and.stars"
        case .aiContext:       nil  // 不在 UI 中显示
        case .contextBreak:   "scissors"  // 上下文断点图标
        case nil:              nil
        }
    }

    /// 根据 `systemMessageType` 返回对应颜色。
    private var systemMessageColor: Color {
        // 直连时背景是代理的品牌色，橙色、红色和灰色的字在上面看不清
        if presentationState?.isActive == true { return .primary }
        return switch message.systemMessageType {
        case .connected:       .green
        case .disconnected:    .secondary
        case .connectionLost:  .red
        case .reconnected:     .orange
        case .connectionFailed: .red
        case .error:           .orange
        case .commandDenied:   .red
        case .skillLoaded:     .secondary
        case .aiContext:       .clear  // 不在 UI 中显示
        case .contextBreak:   .secondary  // 上下文断点颜色
        case .info, nil:       .secondary
        }
    }

    @ViewBuilder
    private var assistantBubbleOutline: some View {
        if isDirectStyled {
            RoundedRectangle(cornerRadius: Theme.bubbleCornerRadius)
                .stroke(.white.opacity(0.16), lineWidth: 1)
        }
    }

    private var isDirectStyled: Bool {
        if presentationState?.isActive == true { return true }
        if case .directAgent = message.source { return true }
        return false
    }

    /// 代理名称等的颜色。直连时背景也是代理的品牌色，不能再用同色系的字。
    private var agentAccentColor: Color {
        presentationState?.isActive == true ? .primary : modeColors.accentColor
    }

    private var directAgentLabel: String? {
        guard case .directAgent(let name) = message.source else { return nil }
        return name
    }

    private var bubbleShadowColor: Color {
        guard isDirectStyled else { return .clear }
        return modeColors.accentColor.opacity(0.22)
    }
}
