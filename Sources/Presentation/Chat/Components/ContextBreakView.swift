/// 文件说明：ContextBreakView，上下文分割分隔线 UI 组件。
import SwiftUI

/// ContextBreakView：
/// 显示"已清理上下文 · 时间"分隔线，标记 AI 上下文的起始边界。
struct ContextBreakView: View {
    let timestamp: Date
    /// 从上面这段对话里整理记忆的结果。没有新内容时不显示。
    var learningResult: MemoryService.LearningResult = .nothingNew
    var onShowMemory: () -> Void = {}
    var onRetryLearning: () -> Void = {}

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                line
                Text(labelText)
                    .font(.caption2)
                    .foregroundStyle(Color.secondary.opacity(0.5))
                    // 先给文字留够宽度，剩下的才画线
                    .layoutPriority(1)
                line
            }
            switch learningResult {
            case .saved(let count):
                note(String(localized: "Added to memory: \(count)", bundle: LanguageSettings.currentBundle), systemImage: "bookmark", action: onShowMemory)
            case .failed:
                note(
                    String(localized: "Could not update the memory. Tap to try again.", bundle: LanguageSettings.currentBundle),
                    systemImage: "arrow.clockwise", action: onRetryLearning
                )
            case .nothingNew:
                EmptyView()
            }
        }
        .padding(.vertical, 12)
    }

    private func note(_ text: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(text, systemImage: systemImage)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
    }

    private var line: some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.3))
            .frame(height: 0.5)
    }

    private var labelText: String {
        let timeString = timestamp.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(LanguageSettings.currentLocale))
        return String(localized: "Context cleared · \(timeString)", bundle: LanguageSettings.currentBundle)
    }
}
