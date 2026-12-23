/// 文件说明：ChatMessageListView，承载聊天消息区渲染、滚动跟随与直连模式覆盖层。
import SwiftUI

enum BubbleGesturePhase: Equatable {
    case idle
    case pulling(progress: CGFloat)
    case armed
    case retracting(from: CGFloat)
    case burst
}

/// 将高频流式状态读取下沉，避免整个消息列表跟着流式 token 一起重绘。
private struct StreamingMessageBubbleView: View {
    let message: Message
    let viewModel: ChatViewModel
    let agentType: AgentType?
    let presentationState: DirectModePresentationState
    let showsAvatar: Bool
    let onOpenStep: (ToolStep) -> Void

    var body: some View {
        MessageBubbleView(
            message: message,
            liveContentText: viewModel.activeContentText.isEmpty ? nil : viewModel.activeContentText,
            activeSteps: viewModel.activeSteps,
            isRetrying: viewModel.isRetrying,
            agentStreamEvents: viewModel.agentStreamEvents,
            isAgentExecuting: viewModel.isAgentExecuting,
            serverIconImage: viewModel.serverIconImage,
            agentType: agentType,
            modeColors: presentationState.modeColors,
            presentationState: presentationState,
            showsAvatar: showsAvatar,
            onOpenStep: onOpenStep
        )
    }
}

/// 将实时推理内容的观察范围限制在单独子视图内。
private struct StreamingThinkingBubbleView: View {
    let viewModel: ChatViewModel
    let onToggle: () -> Void

    var body: some View {
        if !viewModel.activeReasoningText.isEmpty {
            HStack {
                ThinkingBubbleView(
                    reasoningContent: viewModel.activeReasoningText,
                    isLiveStreaming: viewModel.isReasoningActive,
                    onToggle: onToggle
                )
                Spacer(minLength: 60)
            }
        }
    }
}

/// 精简后的直连模式背景，仅保留品牌色渐变和柔光，删除未被复用的复杂纹理视图。
private struct DirectModeBackground: View {
    let agentType: AgentType

    var body: some View {
        ZStack {
            LinearGradient(
                colors: Theme.directMode(for: agentType).agentAvatarGradient,
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            RadialGradient(
                colors: [.white.opacity(0.18), .clear],
                center: .top,
                startRadius: 0,
                endRadius: 280
            )
        }
        .ignoresSafeArea()
    }
}

/// 精简后的代理连接遮罩，保留连接状态反馈，移除装饰性较强的独立文件实现。
private struct AgentConnectingOverlay: View {
    let agentType: AgentType
    @State private var isPulsing = false

    var body: some View {
        ZStack {
            DirectModeBackground(agentType: agentType)
                .opacity(0.9)

            VStack(spacing: 16) {
                agentIcon
                    .font(.system(size: 42, weight: .light))
                    .foregroundStyle(.white)
                    .scaleEffect(isPulsing ? 1.08 : 0.94)
                    .opacity(isPulsing ? 1 : 0.65)
                    .animation(.easeInOut(duration: 1).repeatForever(autoreverses: true), value: isPulsing)

                Text(String(localized: "Connecting to \(agentType.displayName)…", bundle: LanguageSettings.currentBundle))
                    .font(.headline)
                    .foregroundStyle(.white)

                Text(String(localized: "Starting agent, please wait", bundle: LanguageSettings.currentBundle))
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.8))
            }
            .padding(24)
        }
        .onAppear { isPulsing = true }
    }

    @ViewBuilder
    private var agentIcon: some View {
        if let symbol = agentType.systemIcon {
            Image(systemName: symbol)
        } else if let emoji = agentType.iconEmoji {
            Text(emoji)
        }
    }
}

enum BubbleGestureEvent {
    case geometryChanged
    case dragEnded
    case animationCompleted
}

struct BubbleGestureReducer {
    private static let displayThreshold: CGFloat = 5
    private static let armedThreshold: CGFloat = BubblePullInteraction.armedOverscrollPoints

    struct State {
        let phase: BubbleGesturePhase
        let shouldFireReadyHaptic: Bool
        let shouldTriggerContextBreak: Bool
    }

    static func reduce(
        phase: BubbleGesturePhase,
        isDragging: Bool,
        isNearBottom: Bool,
        overscroll: CGFloat,
        canTrigger: Bool,
        event: BubbleGestureEvent
    ) -> State {
        guard canTrigger else {
            return State(
                phase: .idle,
                shouldFireReadyHaptic: false,
                shouldTriggerContextBreak: false
            )
        }

        let nextPhase: BubbleGesturePhase

        switch event {
        case .geometryChanged:
            nextPhase = geometryPhase(
                currentPhase: phase,
                isDragging: isDragging,
                isNearBottom: isNearBottom,
                overscroll: overscroll
            )
        case .dragEnded:
            nextPhase = dragEndedPhase(from: phase)
        case .animationCompleted:
            nextPhase = animationCompletedPhase(from: phase)
        }

        let didEnterArmed = phase != .armed && nextPhase == .armed
        let shouldFireReadyHaptic = event == .geometryChanged && didEnterArmed
        let shouldTriggerContextBreak = event == .dragEnded && phase == .armed && nextPhase == .burst

        return State(
            phase: nextPhase,
            shouldFireReadyHaptic: shouldFireReadyHaptic,
            shouldTriggerContextBreak: shouldTriggerContextBreak
        )
    }

    static func gestureEnabled(
        canTriggerContextBreak: Bool,
        isKeyboardVisible: Bool
    ) -> Bool {
        canTriggerContextBreak && !isKeyboardVisible
    }

    private static func geometryPhase(
        currentPhase: BubbleGesturePhase,
        isDragging: Bool,
        isNearBottom: Bool,
        overscroll: CGFloat
    ) -> BubbleGesturePhase {
        switch currentPhase {
        case .retracting, .burst:
            return currentPhase
        default:
            break
        }

        // 松手瞬间 isDragging 可能已 false，但 dragEnded 尚未处理；保留 armed 以免误清成 idle 导致无法 burst
        if currentPhase == .armed, !isDragging {
            return .armed
        }

        guard isDragging, isNearBottom, overscroll > displayThreshold else {
            return .idle
        }

        if overscroll >= armedThreshold {
            return .armed
        }

        let normalizedProgress = min(max(overscroll / armedThreshold, 0), 1)
        return .pulling(progress: normalizedProgress)
    }

    private static func dragEndedPhase(from phase: BubbleGesturePhase) -> BubbleGesturePhase {
        switch phase {
        case .pulling(let progress):
            return .retracting(from: progress)
        case .armed:
            return .burst
        default:
            return .idle
        }
    }

    private static func animationCompletedPhase(from phase: BubbleGesturePhase) -> BubbleGesturePhase {
        switch phase {
        case .retracting, .burst:
            return .idle
        default:
            return phase
        }
    }
}

/// 决定聊天列表要不要停在最新消息。
///
/// 只有用户自己往上翻才停止跟随。内容变高、键盘弹出时离末尾变远，仍然跟随。
/// 尺寸一起变的时候不能按位置判断：系统先报告新的高度，过一会儿才报告新的位置。
@MainActor
final class ChatListFollower {
    nonisolated struct Position: Equatable {
        var offset: CGFloat
        var contentHeight: CGFloat
        var visibleHeight: CGFloat

        /// 离末尾还有多远。内容刚变矮、列表还没跟上时是负数。
        var distanceFromEnd: CGFloat { contentHeight - offset - visibleHeight }
        /// 离末尾不远也算在末尾，不用滚得分毫不差。
        var isNearEnd: Bool { distanceFromEnd < 100 }
    }

    /// 用户拖动列表，或者松手后还在滑行。
    var isUserScrolling = false
    private var position: Position?
    private var settling: Task<Void, Never>?

    /// 列表的位置或尺寸变了。
    /// - Parameters:
    ///   - isFollowing: 是否停在最新消息。
    ///   - isHeld: 内容变高时，系统会不会自己停在末尾。用户翻动过就不会了。
    ///   - scrollToEnd: 滚到末尾。
    func update(to new: Position, isFollowing: Binding<Bool>, isHeld: Bool, scrollToEnd: @escaping @MainActor () -> Void) {
        let old = position ?? new
        position = new
        settling?.cancel()
        let isResized = new.contentHeight != old.contentHeight || new.visibleHeight != old.visibleHeight
        // 尺寸没变却往上走了，也是用户在翻：点状态栏回到顶部，或者用旁白、键盘翻页
        if isUserScrolling || (!isResized && new.offset < old.offset) {
            isFollowing.wrappedValue = new.isNearEnd
        }
        guard !isUserScrolling else { return }
        // 系统自己会停住时不插手，否则点状态栏后刚开始的滚动会被打断
        if isFollowing.wrappedValue, isResized, new.offset >= old.offset, !isHeld || new.distanceFromEnd < 0 {
            scrollToEnd()
        }
        settling = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard let self, !Task.isCancelled, !self.isUserScrolling else { return }
            if !isFollowing.wrappedValue {
                isFollowing.wrappedValue = new.isNearEnd
            } else if !isHeld || abs(new.distanceFromEnd) > 1 {
                // 一次出现很长的回答，或者弹出键盘时，系统不会自己停到末尾。等尺寸不再变了再滚一次
                scrollToEnd()
            }
        }
    }
}

extension ChatListFollower.Position {
    nonisolated init(_ geometry: ScrollGeometry) {
        // 标题栏压在列表上，containerSize 不含这一段，用它算出来的末尾会差一截
        self.init(
            offset: geometry.visibleRect.minY,
            contentHeight: geometry.contentSize.height,
            visibleHeight: geometry.visibleRect.height
        )
    }
}

struct ChatMessageListView: View {
    let viewModel: ChatViewModel
    @Binding var isNearBottom: Bool
    /// 点击服务器头像时的回调
    var onServerAvatarTap: (() -> Void)? = nil
    /// 点击「已记住几条」时的回调
    var onShowMemory: () -> Void = {}

    private static let bubbleRetractDuration: Double = 0.2
    /// 列表一次画多少条消息。
    private static let pageSize = 40
    private static let bubbleBurstDuration: TimeInterval = BubblePullInteraction.membraneBurstDuration
    /// 进出直连模式时背景淡入淡出。不能加在整个列表上，那样滚到末尾时会被动画拉回去。
    private static let modeAnimation = Animation.spring(response: 0.32, dampingFraction: 0.86)

    @Environment(\.colorScheme) private var colorScheme
    /// 气泡手势阶段
    @State private var bubblePhase: BubbleGesturePhase = .idle
    /// 是否正在拖动
    @GestureState private var isDragging: Bool = false
    /// 回缩动画进度
    @State private var retractingProgress: CGFloat? = nil
    /// 底部实时 rubber-band overscroll，与显示层共用，避免 pulling → armed 时 offset 跳变
    @State private var bubbleLiveOverscroll: CGFloat = 0
    /// 键盘显示期间禁用底部 clear-context 手势，避免收键盘时误触发。
    @State private var isKeyboardVisible: Bool = false
    /// 正在查看详情的工具步骤。放在列表上，新消息让那一行滚出屏幕时详情不会跟着关闭。
    @State private var openedStep: ToolStep?
    @State private var follower = ChatListFollower()
    /// 使用 ScrollPosition 精确控制滚动锚点，避免 defaultScrollAnchor 在键盘弹出时导致布局跳变。
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    /// 离列表顶部不远，该画出更早的消息了。
    @State private var isNearTop = false
    /// 点了状态栏等，列表正在自己滚动。
    @State private var isScrollAnimating = false
    /// 用户往上翻时，列表从这一条开始画。停在末尾时为 `nil`，只画最新的一页。
    @State private var firstShownID: UUID?

    var body: some View {
        let shown = shownMessages
        ScrollView {
            // 不用 LazyVStack：它先估算没画出来的行有多高，各行相差很大时会停在空白处
            VStack(spacing: Theme.messageSpacing) {
                if shown.startIndex > 0 || viewModel.hasOlderMessages {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                ForEach(shown) { message in
                    if message.systemMessageType == .contextBreak {
                        ContextBreakView(
                            timestamp: message.timestamp,
                            learningResult: viewModel.learningResults[message.id] ?? .nothingNew,
                            onShowMemory: onShowMemory,
                            onRetryLearning: { Task { await viewModel.learn(beforeBreak: message.id) } }
                        )
                            .id(message.id)
                    } else {
                        let isBeforeBreak = viewModel.messageIDsBeforeBreak.contains(message.id)

                        if !message.isLoading,
                           let reasoning = message.reasoningContent, !reasoning.isEmpty {
                            let precedesStep = message.toolCall != nil
                            HStack {
                                ThinkingBubbleView(
                                    reasoningContent: reasoning,
                                    isLiveStreaming: false,
                                    isCompact: precedesStep,
                                    onToggle: stayInPlace
                                )
                                Spacer(minLength: precedesStep ? 0 : 60)
                            }
                            .padding(.leading, precedesStep ? 48 : 0)
                            .opacity(isBeforeBreak ? 0.6 : 1.0)
                            .id("thinking-\(message.id)")
                        }

                        if message.isLoading && viewModel.isProcessing {
                            StreamingThinkingBubbleView(viewModel: viewModel, onToggle: stayInPlace)
                                .id("live-thinking")
                        }

                        if message.isLoading {
                            StreamingMessageBubbleView(
                                message: message,
                                viewModel: viewModel,
                                agentType: viewModel.directModePresentation.chatMode.agentType,
                                presentationState: viewModel.directModePresentation,
                                showsAvatar: !viewModel.idsWithoutAvatar.contains(message.id),
                                onOpenStep: { openedStep = $0 }
                            )
                            .opacity(isBeforeBreak ? 0.6 : 1.0)
                            .id(message.id)
                        } else {
                            let isQueued = viewModel.queuedMessageIDs.contains(message.id)
                            MessageBubbleView(
                                message: message,
                                serverIconImage: viewModel.serverIconImage,
                                agentType: nil,
                                modeColors: viewModel.directModePresentation.modeColors,
                                presentationState: viewModel.directModePresentation,
                                showsAvatar: !viewModel.idsWithoutAvatar.contains(message.id),
                                onOpenStep: { openedStep = $0 },
                                onServerAvatarTap: onServerAvatarTap,
                                onAnswerQuestion: viewModel.answerableQuestionMessageID == message.id
                                    ? { answer in
                                        isNearBottom = true
                                        viewModel.answerQuestion(answer)
                                    }
                                    : nil
                            )
                            .opacity(isQueued ? 0.5 : (isBeforeBreak ? 0.6 : 1.0))
                            .contextMenu(menuItems: {
                                if isQueued {
                                    Button(role: .destructive) {
                                        viewModel.recallQueuedMessage(message.id)
                                    } label: {
                                        Label(
                                            String(localized: "Recall", bundle: LanguageSettings.currentBundle),
                                            systemImage: "arrow.uturn.backward"
                                        )
                                    }
                                }
                            })
                            .id(message.id)
                        }
                    }
                }
                // 边距放在每一行上。放在整个列表外面的话，滚到末尾时列表会往左偏掉这段边距
                .padding(.horizontal, Theme.screenPadding)
            }
            .scrollTargetLayout()
            .padding(.vertical, 8)
            .environment(\.colorScheme, textScheme)
            .environment(\.isOnBrandColor, viewModel.directModePresentation.isActive)
        }
        .scrollPosition($scrollPosition)
        .scrollDismissesKeyboard(.interactively)
        .simultaneousGesture(TapGesture().onEnded {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        })
        .simultaneousGesture(
            DragGesture()
                .updating($isDragging) { _, state, _ in
                    state = true
                }
                .onEnded { _ in
                    handleBubbleDragEnded()
                }
        )
        .onScrollPhaseChange { _, phase, context in
            // 手指离开时先按停下的位置判断，再算滚动结束
            updateFollower(to: .init(context.geometry))
            follower.isUserScrolling = phase == .interacting || phase == .decelerating
            isScrollAnimating = phase == .animating
        }
        .onScrollGeometryChange(for: ChatListFollower.Position.self, of: ChatListFollower.Position.init) { _, position in
            updateFollower(to: position)
        }
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            let overscroll = geometry.contentOffset.y + geometry.containerSize.height - geometry.contentSize.height
            return overscroll > 0 ? overscroll : 0
        } action: { _, newValue in
            bubbleLiveOverscroll = newValue
            let state = BubbleGestureReducer.reduce(
                phase: bubblePhase,
                isDragging: isDragging,
                isNearBottom: isNearBottom,
                overscroll: newValue,
                canTrigger: BubbleGestureReducer.gestureEnabled(
                    canTriggerContextBreak: viewModel.canTriggerContextBreak,
                    isKeyboardVisible: isKeyboardVisible
                ),
                event: .geometryChanged
            )
            bubblePhase = state.phase

            if state.shouldFireReadyHaptic {
                HapticFeedback.bubbleReady()
            }
        }
        .onScrollGeometryChange(for: Bool.self) { $0.visibleRect.minY + $0.contentInsets.top < 100 } action: { isNearTop = $1 }
        .task(id: needsOlderMessages) {
            // 补上以后一般就离开顶部了。补得太少就接着补
            while needsOlderMessages, !Task.isCancelled, await showOlderMessages() {
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        .onChange(of: isNearBottom) {
            guard !isNearBottom else { return }
            // 用户在往上翻，来了新消息也不能去掉正在看的
            firstShownID = shownMessages.first?.id
            // 不是用手指翻的，系统仍以为要停在末尾，内容一变就会拉回去
            if !scrollPosition.isPositionedByUser { leaveEnd() }
        }
        .onChange(of: viewModel.messages.count) {
            if viewModel.isPrependingMessages {
                // prepend 时不自动滚动，保持当前位置
                return
            }
            if isNearBottom {
                firstShownID = nil
                scrollToEnd()
            }
        }
        .onChange(of: viewModel.canTriggerContextBreak) { _, canTrigger in
            if !BubbleGestureReducer.gestureEnabled(
                canTriggerContextBreak: canTrigger,
                isKeyboardVisible: isKeyboardVisible
            ) {
                bubblePhase = .idle
            }
        }
        .onChange(of: isKeyboardVisible) { _, visible in
            if visible {
                bubblePhase = .idle
            }
        }
        .onChange(of: bubblePhase) { _, newPhase in
            switch newPhase {
            case .retracting(let progress):
                retractingProgress = progress
                withAnimation(.easeOut(duration: Self.bubbleRetractDuration)) {
                    retractingProgress = 0
                }
            default:
                retractingProgress = nil
            }
        }
        .sheet(item: $openedStep) { step in
            ToolStepDetailView(step: step)
                .presentationDetents([.medium, .large])
        }
        .overlay(alignment: .bottom) {
            if bubblePhase != .idle {
                BubbleBurstView(state: bubbleDisplayState)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            isKeyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
            isKeyboardVisible = false
        }
        .background {
            ZStack {
                if case .directAgent(_, let agentType) = viewModel.directModePresentation.chatMode {
                    DirectModeBackground(agentType: agentType)
                        .transition(.opacity)
                        .overlay(alignment: .top) {
                            LinearGradient(
                                colors: [
                                    viewModel.directModePresentation.modeColors.accentColor.opacity(0.18),
                                    .clear
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: 180)
                            .allowsHitTesting(false)
                        }
                }
            }
            .animation(Self.modeAnimation, value: viewModel.directModePresentation)
        }
        .overlay {
            ZStack {
                if viewModel.directSessionCoordinator.isConnectingToAgent, let agentType = viewModel.directSessionCoordinator.connectingAgentType {
                    AgentConnectingOverlay(agentType: agentType)
                        .transition(.opacity)
                }
            }
            .animation(Self.modeAnimation, value: viewModel.directModePresentation)
        }
    }

    private func updateFollower(to position: ChatListFollower.Position) {
        follower.update(
            to: position,
            isFollowing: $isNearBottom,
            isHeld: scrollPosition.edge == .bottom && !scrollPosition.isPositionedByUser,
            scrollToEnd: scrollToEnd
        )
    }

    /// 直连时背景是代理的品牌色。背景偏深时，浅色模式的黑字、灰字看不清。
    private var textScheme: ColorScheme {
        let presentation = viewModel.directModePresentation
        return presentation.isActive && presentation.modeColors.isDark ? .dark : colorScheme
    }

    /// 直接跳到末尾，不带动画。
    private func scrollToEnd() {
        withTransaction(\.disablesAnimations, true) {
            scrollPosition.scrollTo(edge: .bottom)
        }
    }

    /// 用户展开了一段内容，要从头读起，不能滚到末尾。
    private func stayInPlace() {
        isNearBottom = false
        leaveEnd()
    }

    /// 不再要求系统停在末尾，列表留在原地。
    private func leaveEnd() { scrollPosition = ScrollPosition() }

    /// 列表里画出来的消息：从 `firstShownID` 开始，至少有最新的一页。
    private var shownMessages: ArraySlice<Message> {
        let messages = viewModel.displayMessages
        let newestPage = max(0, messages.count - Self.pageSize)
        let first = firstShownID.flatMap { id in messages.firstIndex { $0.id == id } } ?? newestPage
        return messages[min(first, newestPage)...]
    }

    /// 用户翻到了顶部。刚打开时列表也在顶部，不算；列表自己还在滚动时先不补，补了位置会被它盖掉。
    private var needsOlderMessages: Bool { isNearTop && !isNearBottom && !isScrollAnimating }

    /// 往上多画一页，都画出来了就先从数据库读取。之后仍停在原来看到的那一条。
    /// - Returns: 有没有更早的消息补上来。
    private func showOlderMessages() async -> Bool {
        guard let first = shownMessages.first?.id else { return false }
        if viewModel.displayMessages.first?.id == first { await viewModel.loadOlderMessages() }
        // 读取期间用户可能已经翻走了
        guard needsOlderMessages else { return false }
        let messages = viewModel.displayMessages
        guard let index = messages.firstIndex(where: { $0.id == first }), index > 0 else { return false }
        firstShownID = messages[max(0, index - Self.pageSize)].id
        scrollPosition.scrollTo(id: first, anchor: .top)
        return true
    }

    private var bubbleDisplayState: BubbleGestureState {
        Self.bubbleDisplayState(
            phase: bubblePhase,
            retractingProgress: retractingProgress,
            liveOverscroll: bubbleLiveOverscroll
        )
    }

    static func bubbleDisplayState(
        phase: BubbleGesturePhase,
        retractingProgress: CGFloat?,
        liveOverscroll: CGFloat = 0
    ) -> BubbleGestureState {
        let armedThreshold: CGFloat = BubblePullInteraction.armedOverscrollPoints
        let visualCap = BubblePullInteraction.visualFullOverscrollPoints
        let displayOffset = min(liveOverscroll, visualCap)
        switch phase {
        case .idle:
            return .idle
        case .pulling:
            return .pulling(offset: displayOffset)
        case .armed:
            return .ready(offset: displayOffset)
        case .retracting(let progress):
            let displayProgress = retractingProgress ?? progress
            return .pulling(offset: displayProgress * armedThreshold)
        case .burst:
            return .burst
        }
    }

    private func handleBubbleDragEnded() {
        let state = BubbleGestureReducer.reduce(
            phase: bubblePhase,
            isDragging: false,
            isNearBottom: isNearBottom,
            overscroll: 0,
            canTrigger: BubbleGestureReducer.gestureEnabled(
                canTriggerContextBreak: viewModel.canTriggerContextBreak,
                isKeyboardVisible: isKeyboardVisible
            ),
            event: .dragEnded
        )
        bubblePhase = state.phase

        let expectedPhase = state.phase
        switch state.phase {
        case .burst:
            if state.shouldTriggerContextBreak {
                Task {
                    await viewModel.triggerContextBreak()
                    scheduleBubbleAnimationCompletion(after: .seconds(Self.bubbleBurstDuration), expectedPhase: expectedPhase)
                }
            } else {
                scheduleBubbleAnimationCompletion(after: .seconds(Self.bubbleBurstDuration), expectedPhase: expectedPhase)
            }
        case .retracting:
            scheduleBubbleAnimationCompletion(after: .seconds(Self.bubbleRetractDuration), expectedPhase: expectedPhase)
        default:
            break
        }
    }

    private func scheduleBubbleAnimationCompletion(after delay: Duration, expectedPhase: BubbleGesturePhase) {
        let targetPhase = expectedPhase
        Task {
            try? await Task.sleep(for: delay)
            guard bubblePhase == targetPhase else { return }
            let state = BubbleGestureReducer.reduce(
                phase: bubblePhase,
                isDragging: false,
                isNearBottom: isNearBottom,
                overscroll: 0,
                canTrigger: BubbleGestureReducer.gestureEnabled(
                    canTriggerContextBreak: viewModel.canTriggerContextBreak,
                    isKeyboardVisible: isKeyboardVisible
                ),
                event: .animationCompleted
            )
            bubblePhase = state.phase
        }
    }
}
