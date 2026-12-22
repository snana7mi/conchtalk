/// 文件说明：ToolStepDetailView，工具步骤的详情：完整的命令、改动、输出和执行信息。
import SwiftUI

/// ToolStepDetailView：从聊天里点开一个步骤时显示，全部文字可以选取和拷贝。
struct ToolStepDetailView: View {
    let step: ToolStep
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let summary = ToolCallSummary(step.call)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(summary.title).font(.headline)
                    if let note = step.note {
                        Text(note).font(.callout).foregroundStyle(.red)
                    }
                    if !summary.target.isEmpty {
                        section(
                            summary.isCommand
                                ? String(localized: "Command", bundle: LanguageSettings.currentBundle)
                                : String(localized: "Target", bundle: LanguageSettings.currentBundle),
                            copying: summary.target
                        ) {
                            Text(summary.target).font(.footnote.monospaced())
                        }
                    }
                    if !summary.changes.isEmpty {
                        section(String(localized: "Changes", bundle: LanguageSettings.currentBundle)) {
                            horizontallyScrolling { DiffLinesView(lines: summary.changes, font: .footnote.monospaced()) }
                        }
                    }
                    if step.note == nil { outputSection }
                    facts
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle(String(localized: "Step Details", bundle: LanguageSettings.currentBundle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done", bundle: LanguageSettings.currentBundle)) { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private var outputSection: some View {
        let lines = step.outputLines
        let text = lines.joined(separator: "\n")
        section(String(localized: "Output", bundle: LanguageSettings.currentBundle), copying: text.isEmpty ? nil : text) {
            if text.isEmpty {
                Text(String(localized: "No output", bundle: LanguageSettings.currentBundle))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if lines.contains(where: { $0.count > 300 }) {
                // 特别长的行横向滚动没法读
                Text(verbatim: text).font(.footnote.monospaced())
            } else {
                horizontallyScrolling { Text(verbatim: text).font(.footnote.monospaced()) }
            }
        }
    }

    /// 表格类输出折行后没法对齐，所以横向滚动。
    private func horizontallyScrolling(@ViewBuilder _ content: () -> some View) -> some View {
        ScrollView(.horizontal) { content() }
            .scrollIndicators(.hidden)
    }

    private func section(_ title: String, copying text: String? = nil, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if let text { CopyButton(text: text) }
            }
            content()
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private var facts: some View {
        VStack(alignment: .leading, spacing: 4) {
            fact(String(localized: "Tool", bundle: LanguageSettings.currentBundle), step.call.toolName)
            if case .finished(let outcome?) = step.state {
                if let code = outcome.exitCode {
                    fact(String(localized: "Exit code", bundle: LanguageSettings.currentBundle), String(code))
                }
                if let duration = outcome.duration {
                    fact(String(localized: "Duration", bundle: LanguageSettings.currentBundle), ToolStep.format(duration))
                }
            }
            if let date = step.date {
                fact(
                    String(localized: "Finished at", bundle: LanguageSettings.currentBundle),
                    date.formatted(Date.FormatStyle(date: .abbreviated, time: .standard, locale: LanguageSettings.currentLocale))
                )
            }
        }
        .font(.footnote)
    }

    private func fact(_ name: String, _ value: String) -> some View {
        LabeledContent(name) {
            Text(value).monospacedDigit().textSelection(.enabled)
        }
        .foregroundStyle(.secondary)
    }
}

/// CopyButton：拷贝后短暂显示对勾。
private struct CopyButton: View {
    let text: String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            copied = true
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.footnote)
                .contentTransition(.symbolEffect(.replace))
                .frame(minWidth: 44, minHeight: 28, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(String(localized: "Copy", bundle: LanguageSettings.currentBundle)))
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}
