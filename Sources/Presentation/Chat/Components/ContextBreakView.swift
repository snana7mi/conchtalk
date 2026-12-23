/// 文件说明：ContextBreakView，上下文分割分隔线 UI 组件。
import SwiftUI

/// ContextBreakView：
/// 显示"已清理上下文 · 时间"分隔线，标记 AI 上下文的起始边界。
struct ContextBreakView: View {
    let timestamp: Date
    /// 清理时从上面这段对话里记住了几条，没有就不显示。
    var savedFacts = 0
    var onShowMemory: () -> Void = {}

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
            if savedFacts > 0 {
                Button(action: onShowMemory) {
                    Label(String(localized: "Added to memory: \(savedFacts)", bundle: LanguageSettings.currentBundle), systemImage: "bookmark")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 12)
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
