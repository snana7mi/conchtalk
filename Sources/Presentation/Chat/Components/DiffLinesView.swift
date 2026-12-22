/// 文件说明：DiffLinesView，逐行显示文件改动，审批卡片和工具步骤共用。
import SwiftUI

/// DiffLinesView：新增为绿色加号，删除为红色减号。
struct DiffLinesView: View {
    let lines: [DiffLine]
    var font: Font = Theme.commandFont
    /// 每行只占一行，超出部分截断。
    var isTruncated = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                row(line)
                    .font(font)
                    .lineLimit(isTruncated ? 1 : nil)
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
