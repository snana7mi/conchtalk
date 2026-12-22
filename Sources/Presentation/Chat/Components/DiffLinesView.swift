/// 文件说明：DiffLinesView，逐行显示文件改动，审批卡片和工具步骤共用。
import SwiftUI

/// DiffLinesView：新增为绿色加号，删除为红色减号。
struct DiffLinesView: View {
    let lines: [DiffLine]
    var font: Font = Theme.commandFont
    /// 每行只占一行，超出部分截断。
    var isTruncated = false

    /// 每行是一个单独的视图，几千行一起排版会卡住界面。
    static let maxLines = 400

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(lines.prefix(Self.maxLines).enumerated()), id: \.offset) { _, line in
                row(line)
                    .font(font)
                    .lineLimit(isTruncated ? 1 : nil)
            }
            if lines.count > Self.maxLines {
                Text(String(localized: "\(lines.count - Self.maxLines) more lines", bundle: LanguageSettings.currentBundle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ line: DiffLine) -> Text {
        switch line {
        case .context(let text): Text(verbatim: "  \(text)").foregroundStyle(.secondary)
        case .added(let text): Text(verbatim: "+ \(text)").foregroundStyle(.green)
        case .removed(let text): Text(verbatim: "- \(text)").foregroundStyle(.red)
        }
    }
}
