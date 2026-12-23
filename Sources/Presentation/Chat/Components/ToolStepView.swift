/// 文件说明：ToolStepView，聊天里的一个工具步骤：状态、说明、执行的内容、结果和耗时。
import SwiftUI

/// SavedStepRow：聊天记录里的步骤。已经有了结果，不会再变，列表因为滚动或新内容刷新时不重新计算。
struct SavedStepRow: View, Equatable {
    let message: Message
    let onOpen: ((ToolStep) -> Void)?

    nonisolated static func == (lhs: SavedStepRow, rhs: SavedStepRow) -> Bool {
        lhs.message.id == rhs.message.id
    }

    var body: some View {
        if let step = ToolStep(message) { ToolStepView(step: step, onOpen: onOpen) }
    }
}

/// ToolStepView：
/// 不用点开就能看到做了什么、是否成功、花了多久；点一下查看完整的命令、改动和输出。
struct ToolStepView: View {
    let step: ToolStep
    /// 点按时打开详情。进行中的步骤没有。
    var onOpen: ((ToolStep) -> Void)? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric private var iconWidth: CGFloat = 16

    private static let maxChangedLines = 6

    var body: some View {
        if let onOpen {
            Button { onOpen(step) } label: { card }
                .buttonStyle(.plain)
                .accessibilityHint(Text(String(localized: "Shows the full command and output", bundle: LanguageSettings.currentBundle)))
        } else {
            card
        }
    }

    private var card: some View {
        let summary = ToolCallSummary(step.call)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            statusIcon
                .frame(width: iconWidth)
            VStack(alignment: .leading, spacing: 4) {
                header(summary)
                if !summary.target.isEmpty { target(summary) }
                if let note = step.note {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                if !summary.changes.isEmpty, !step.isFailure {
                    changes(summary.changes)
                } else if let preview = step.preview {
                    output(preview)
                }
                if case .running(let since) = step.state {
                    ConchHeartbeatView(since: since)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .chatCardBackground(Theme.commandBubbleColor)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }

    private func header(_ summary: ToolCallSummary) -> some View {
        // 大字号时一行放不下，结果写在标题下面
        let titleAndResult = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 6))
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            titleAndResult {
                Text(summary.title)
                    .font(.callout)
                    .foregroundStyle(step.state == .waiting ? .secondary : .primary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 4 : 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !trailingText.isEmpty {
                    Text(trailingText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(isRefused ? .red : step.isFailure ? .orange : .secondary)
                        .layoutPriority(1)
                }
            }
            if onOpen != nil {
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var trailingText: String {
        switch step.state {
        case .waiting: String(localized: "Queued", bundle: LanguageSettings.currentBundle)
        case .awaitingApproval: String(localized: "Waiting for your approval", bundle: LanguageSettings.currentBundle)
        case .running: ""
        case .finished: step.resultText
        }
    }

    private func target(_ summary: ToolCallSummary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if summary.isCommand {
                Text(verbatim: "$").foregroundStyle(tint)
            } else {
                Image(systemName: ToolDisplayInfo.icon(for: step.call.toolName))
                    .foregroundStyle(tint)
            }
            Text(summary.target)
                .foregroundStyle(step.isFailure ? .secondary : .primary)
                .strikethrough(isRefused, color: .red.opacity(0.5))
                .lineLimit(2)
        }
        .font(.caption.monospaced())
    }

    private func output(_ preview: ToolStep.Preview) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            if preview.omitted > 0, preview.showsEnd { omitted(preview.omitted) }
            ForEach(Array(preview.lines.enumerated()), id: \.offset) { _, line in
                // 失败的原因常常在一行的后半段
                Text(verbatim: line.isEmpty ? " " : line).lineLimit(step.isFailure ? 3 : 1)
            }
            if preview.omitted > 0, !preview.showsEnd { omitted(preview.omitted) }
        }
        .font(.caption2.monospaced())
        .foregroundStyle(.secondary)
    }

    private func changes(_ lines: [DiffLine]) -> some View {
        let changed = lines.filter { if case .context = $0 { false } else { true } }
        let count = changed.count == Self.maxChangedLines + 1 ? changed.count : Self.maxChangedLines
        return VStack(alignment: .leading, spacing: 1) {
            DiffLinesView(lines: LineDiff.outdented(Array(changed.prefix(count))), font: .caption2.monospaced(), isTruncated: true)
            if changed.count > count {
                omitted(changed.count - count).font(.caption2.monospaced())
            }
        }
    }

    private func omitted(_ count: Int) -> some View {
        Text(String(localized: "\(count) more lines", bundle: LanguageSettings.currentBundle))
            .foregroundStyle(.tertiary)
    }

    // MARK: - 状态

    @ViewBuilder
    private var statusIcon: some View {
        if case .running = step.state {
            ProgressView()
                .controlSize(.mini)
                // 它没有文字基线，让中心对着标题第一行的中间
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
        } else {
            let status = status
            Image(systemName: status.icon)
                .font(.caption)
                .foregroundStyle(status.color)
                .accessibilityHidden(true)
        }
    }

    private var status: (icon: String, color: Color) {
        switch step.state {
        case .waiting, .running: ("circle.dotted", .secondary)
        case .awaitingApproval: ("hand.raised.fill", .orange)
        case .finished(let outcome):
            switch outcome?.status {
            case nil: ("circle", .secondary)
            case .succeeded: ("checkmark.circle.fill", .green)
            case .failed: ("exclamationmark.circle.fill", .orange)
            case .timedOut: ("clock.badge.exclamationmark", .orange)
            case .connectionLost: ("wifi.exclamationmark", .orange)
            case .denied: ("xmark.circle.fill", .red)
            case .blocked: ("xmark.shield.fill", .red)
            case .notRun: ("minus.circle", .secondary)
            case .cancelled: ("stop.circle", .secondary)
            }
        }
    }

    /// 会改动服务器的步骤用橙色提示符。
    private var tint: Color {
        ToolDisplayInfo.changesServer(step.call) ? .orange : .secondary
    }

    private var isRefused: Bool {
        guard case .finished(let outcome?) = step.state else { return false }
        return outcome.status == .denied || outcome.status == .blocked
    }
}
