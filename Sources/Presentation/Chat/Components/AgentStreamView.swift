/// 文件说明：AgentStreamView，编码代理流式输出的结构化卡片渲染组件。

import SwiftUI

/// AgentStreamView：渲染编码代理的流式事件为结构化卡片。
struct AgentStreamView: View {
    let events: [AgentStreamEvent]
    let isExecuting: Bool
    var accentColor: Color = .orange
    /// 点按已结束的步骤时打开详情。
    var onOpenStep: ((ToolStep) -> Void)? = nil

    @Environment(\.isOnBrandColor) private var isOnBrandColor

    /// 事件流里报告的代理名称。直连模式的气泡上已经写了名称，没有这个事件。
    private var agentName: String? {
        events.lazy.compactMap { if case .agentConnected(let name) = $0 { name } else { nil } }.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let agentName { header(agentName) }

            ForEach(Array(events.enumerated()), id: \.offset) { _, event in
                eventCard(for: event)
            }

            if isExecuting {
                HStack(spacing: 6) {
                    ProgressView()
                        .scaleEffect(0.7)
                    Text(String(localized: "代理执行中...", bundle: LanguageSettings.currentBundle))
                        .font(.caption)
                        .foregroundStyle(isOnBrandColor ? .primary : .secondary)
                }
                .padding(.horizontal, 4)
            }
        }
        .padding(.vertical, 8)
    }

    private func header(_ agentName: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "bolt.fill")
                .foregroundStyle(accentColor)
            Text(agentName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func eventCard(for event: AgentStreamEvent) -> some View {
        switch event {
        case .agentConnected:
            EmptyView()  // 由 agentHeader 渲染，不在卡片流中显示
        case .thinking(let text):
            thinkingCard(text: text)
        case .text(let text):
            textCard(text: text)
        case .tool(let step):
            AgentStepRow(step: step, onOpen: onOpenStep)
                .equatable()
        case .plan(let entries):
            planCard(entries: entries)
        case .completed:
            completedCard
        }
    }

    // MARK: - 卡片样式

    private func thinkingCard(text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                Text(String(localized: "思考", bundle: LanguageSettings.currentBundle))
                    .font(.caption)
            } icon: {
                Image(systemName: "brain")
            }
            .foregroundStyle(accentColor.opacity(0.8))

            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(accentColor.opacity(0.5))
                .frame(width: 3)
        }
        .chatCardBackground(accentColor.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func textCard(text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.primary)
            .padding(.horizontal, 4)
    }

    private func planCard(entries: [AgentPlanEntry]) -> some View {
        PlanChecklistView(entries: entries)
    }

    private var completedCard: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text(String(localized: "任务完成", bundle: LanguageSettings.currentBundle))
                .font(.caption.weight(.medium))
                .foregroundStyle(.green)
        }
        .padding(.horizontal, 12)
    }
}

/// AgentStepRow：代理每输出一段文字整个列表都会刷新，步骤没有变化时不重新计算。
private struct AgentStepRow: View, Equatable {
    let step: AgentToolStep
    let onOpen: ((ToolStep) -> Void)?

    var body: some View {
        ToolStepView(step: ToolStep(step), onOpen: step.outcome == nil ? nil : onOpen)
    }

    nonisolated static func == (lhs: AgentStepRow, rhs: AgentStepRow) -> Bool {
        lhs.step == rhs.step
    }
}
