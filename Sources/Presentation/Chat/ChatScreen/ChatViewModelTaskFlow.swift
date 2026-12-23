/// 文件说明：ChatViewModelTaskFlow，承载消息发送、中断、观察者与交互决策流程。
import Foundation

extension ChatViewModel {
    /// 可回答的 ask_user 问题消息 ID：仅当它是最新可见消息、没有任务在运行且不在直连模式时有效。
    var answerableQuestionMessageID: UUID? {
        guard !isProcessing, !directSessionCoordinator.hasActiveSession,
              let last = messages.last(where: { $0.systemMessageType != .aiContext }),
              last.role == .command,
              last.toolCall?.toolName == AskUserTool.toolName else { return nil }
        return last.id
    }

    /// 点选 ask_user 选项：作为用户消息发送（保留输入框中已有附件）。
    func answerQuestion(_ answer: String) {
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, answerableQuestionMessageID != nil else { return }
        inputText = trimmed
        sendMessage()
    }

    /// 发送消息：用户消息立即持久化，AI 任务通过 enqueueTask 委托给 TaskExecutionCoordinator。
    func sendMessage() {
        let trimmedText = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty || !attachments.isEmpty else { return }

        // 直连模式：消息走 ACP（通过 DirectSessionCoordinator）
        if directSessionCoordinator.hasActiveSession {
            // 代理只收文字。附件留在输入栏里，回到 ConchTalk AI 后还能发
            guard !trimmedText.isEmpty else { return }
            inputText = ""
            error = nil
            sendToDirectAgent(trimmedText)
            return
        }

        // 构建消息内容：新附件信息追加到文本中
        var messageContent = trimmedText
        let newAttachments = attachments
        if !newAttachments.isEmpty {
            // 将新选择的附件移入 pending 池（跨消息保持可用）
            pendingAttachments.append(contentsOf: newAttachments)
            let fileList = newAttachments.map { "\($0.fileName) (\($0.formattedSize))" }.joined(separator: ", ")
            // 附件标签发给 AI，不做本地化
            let attachedLabel = "Attached files"
            if messageContent.isEmpty {
                messageContent = "[\(attachedLabel): \(fileList)]"
            } else {
                messageContent += "\n\n[\(attachedLabel): \(fileList)]"
            }
        }

        inputText = ""
        clearAttachments()
        error = nil

        // 添加用户消息
        let userMsg = Message(role: .user, content: messageContent)
        messages.append(userMsg)

        // 标记消息为排队状态（若当前有活跃任务，消息进入排队）
        let isQueuing = isProcessing || taskCoordinator.hasActiveTask(for: serverID)
        if isQueuing {
            markAsQueued(userMsg.id)
        } else {
            // 无活跃任务，立即进入处理状态
            isProcessing = true
            // 添加 loading 指示器
            let loadingMsg = Message(id: UUID(), role: .assistant, content: "", isLoading: true)
            messages.append(loadingMsg)
            // 重置流式状态
            activeReasoningText = ""
            activeContentText = ""
            isStreaming = true
            isReasoningActive = false
        }

        let capturedAttachments = pendingAttachments
        let userMsgID = userMsg.id
        // 持久化用户消息（句柄入表，撤回时可等待写入完成后再删除）
        let persistTask = Task { [weak self, store, sid = serverID] in
            do {
                try await store.addMessage(userMsg, toServer: sid)
            } catch {
                print("[ChatVM] Failed to persist user message: \(error)")
            }
            self?.messagePersistTasks.removeValue(forKey: userMsgID)
        }
        messagePersistTasks[userMsgID] = persistTask

        pendingEnqueueMessageIDs.insert(userMsgID)
        let previousEnqueue = deferredEnqueueTask
        deferredEnqueueTask = Task { [weak self] in
            // 按发送的先后入队。任务从数据库读取对话，所以要等这条消息存好
            await previousEnqueue?.value
            await persistTask.value
            // 等待期间可能已经撤回，或者断开了连接
            guard let self, self.pendingEnqueueMessageIDs.remove(userMsgID) != nil else { return }
            self.taskCoordinator.enqueueTask(
                taskID: userMsgID,
                serverID: self.serverID,
                text: messageContent,
                server: self.server,
                attachments: capturedAttachments
            )
        }

        if !isQueuing {
            // 注册 observer 以接收实时状态推送
            attachObserver()
        }
    }

    /// 显示分组任务发到这台服务器的消息，前面还有任务时标记为排队。
    func showGroupPrompt(_ message: Message) {
        // 正好在重新加载时，可能已经从数据库读到了
        if !messages.contains(where: { $0.id == message.id }) { messages.append(message) }
        if isProcessing || hasActiveBackgroundTask { markAsQueued(message.id) }
    }

    /// 注册 TaskExecutionCoordinator 状态观察者，实时接收流式状态推送。
    func attachObserver() {
        var isFirstSync = true
        taskCoordinator.setObserver(for: serverID, emitCurrent: true) { [weak self] state in
            guard let self else { return }
            self.activeReasoningText = state.activeReasoningText
            self.activeContentText = state.activeContentText
            self.activeSteps = state.activeSteps
            self.isRetrying = state.isRetrying
            self.agentStreamEvents = state.agentStreamEvents
            self.isAgentExecuting = state.isAgentExecuting
            self.isStreaming = state.isStreaming
            self.isReasoningActive = state.isReasoningActive
            self.isContextCompressing = state.isContextCompressing

            // 排队的消息轮到了
            if state.isStreaming, let executingID = state.currentTaskID {
                self.markAsExecuting(executingID)
            }

            // 中间消息实时追加（通过 ID 去重，确保每条消息只追加一次）
            if let intermediateMsg = state.latestIntermediateMessage,
               !self.messages.contains(where: { $0.id == intermediateMsg.id }) {
                // 模型说完这段话后还有工具调用要执行时，进行中的回复移到它下面
                let isReplying = intermediateMsg.role != .assistant || !state.activeSteps.isEmpty
                if isReplying { self.isStreaming = true }
                self.arrangeMessages(adding: [intermediateMsg], isReplying: isReplying)
            }

            // 首次同步跳过滚动触发，避免抖动
            if isFirstSync {
                isFirstSync = false
            } else {
                self.streamingScrollTrigger &+= 1
            }
            // 审批展示（互斥保护）：审批卡片承载预览/建议规则，按 deadline 自动取消由 coordinator 侧驱动。
            if let request = state.pendingConfirmationRequest {
                self.pendingConfirmationRequest = request
                self.pendingToolCall = request.toolCall
                self.confirmationDeadline = state.confirmationDeadline
                self.showApprovalCard = true
            } else if self.showApprovalCard {
                self.showApprovalCard = false
                self.pendingConfirmationRequest = nil
                self.confirmationDeadline = nil
                self.pendingToolCall = nil
            }

            // Agent 连接模式选择弹窗
            if state.pendingAgentConnection && !self.agentPicker.showAgentPicker && !self.agentPicker.showDirectoryBrowser {
                self.agentPicker.requestAgentPicker(
                    preferredAgentType: state.preferredAgentType,
                    cwd: state.agentCwd
                )
            } else if !state.pendingAgentConnection && self.agentPicker.showAgentPicker {
                // 超时等原因取消
                self.agentPicker.showAgentPicker = false
            } else if !state.pendingAgentConnection && self.agentPicker.showDirectoryBrowser {
                // 超时等原因取消目录浏览器
                self.agentPicker.cancelDirectoryBrowser()
            }

            // 任务完成通知：isStreaming 变为 false 且无活跃任务
            if !state.isStreaming && !self.taskCoordinator.hasActiveTask(for: self.serverID) {
                Task { [weak self] in await self?.syncAfterTaskCompletion() }
            }
        }
    }

    /// 注销状态观察者（离开页面时调用，任务继续运行）。
    func detachObserver() {
        taskCoordinator.setObserver(for: serverID, callback: nil)
    }

    /// 当观察者收到任务完成信号（流式状态被清理）后，重新加载消息以同步最终状态。
    func syncAfterTaskCompletion() async {
        // 从 SwiftData 重新加载完整消息
        await reloadMessagesFromStore()

        removeStaleQueueMarks()
        // 下一条排队的消息已经开始执行，界面继续显示它的进度
        guard !hasActiveBackgroundTask else { return arrangeMessages(isReplying: true) }

        removeLoadingMessages()
        isProcessing = false
        clearTransientStreamingState()
        pendingAttachments.removeAll()
    }

    /// 解析当前待审批工具调用（四态：拒绝 / 仅此一次 / 本会话信任 / 始终允许）。
    func resolveCommand(_ outcome: CommandApproval) {
        showApprovalCard = false
        pendingConfirmationRequest = nil
        confirmationDeadline = nil
        pendingToolCall = nil
        taskCoordinator.resolveToolCall(for: serverID, outcome: outcome)
    }

    /// 显示审批弹窗（兼容旧路径，仅设置基础状态）。
    func presentConfirmation(_ toolCall: ToolCall) {
        pendingToolCall = toolCall
        showConfirmation = true
    }
}
