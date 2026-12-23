/// 文件说明：ServerMemoryView，查看和删除助手记住的关于一台服务器的内容。
import SwiftUI

/// ServerMemoryView：
/// 每次请求都会带上这些内容，所以用户要能看到、能删除，也能关掉自动整理。
struct ServerMemoryView: View {
    let serverID: UUID
    let memoryService: MemoryService
    @Environment(\.dismiss) private var dismiss
    /// 从新到旧，还没读出来时为 nil。
    @State private var facts: [MemoryEntry]?
    /// 刚清理完上下文，那段对话还在整理。
    @State private var isLearning = false
    @State private var learnsAutomatically: Bool
    @State private var confirmsDeleteAll = false

    init(serverID: UUID, memoryService: MemoryService) {
        self.serverID = serverID
        self.memoryService = memoryService
        _learnsAutomatically = State(initialValue: memoryService.learnsAutomatically)
    }

    var body: some View {
        NavigationStack {
            List {
                if isLearning {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(String(localized: "Picking out facts from the last conversation…", bundle: LanguageSettings.currentBundle))
                            .foregroundStyle(.secondary)
                    }
                }
                if let facts, facts.isEmpty, !isLearning {
                    emptyState
                } else if let facts, !facts.isEmpty {
                    Section {
                        ForEach(facts, content: row)
                            .onDelete { offsets in delete(offsets.map { facts[$0] }) }
                    } footer: {
                        let hidden = facts.count - MemoryService.shown(facts.reversed()).count
                        if hidden > 0 {
                            Text(String(localized: "Older facts that no longer fit and are not sent: \(hidden)", bundle: LanguageSettings.currentBundle))
                        }
                    }
                }
                Section {
                    Toggle(String(localized: "Save useful facts automatically", bundle: LanguageSettings.currentBundle), isOn: $learnsAutomatically)
                        .onChange(of: learnsAutomatically) { memoryService.learnsAutomatically = learnsAutomatically }
                } footer: {
                    Text(String(
                        localized: "When you clear the context, or a long conversation is shortened, the conversation is sent to your AI provider once more to pick out facts worth keeping. Saved facts stay on this device and are included in later requests about this server. Passwords and keys that ConchTalk recognizes are not saved. This switch applies to all servers.",
                        bundle: LanguageSettings.currentBundle
                    ))
                }
                if let facts, !facts.isEmpty {
                    Section {
                        Button(String(localized: "Delete All", bundle: LanguageSettings.currentBundle), role: .destructive) {
                            confirmsDeleteAll = true
                        }
                    }
                }
            }
            .navigationTitle(String(localized: "Assistant Memory", bundle: LanguageSettings.currentBundle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done", bundle: LanguageSettings.currentBundle)) { dismiss() }
                }
            }
            .alert(
                String(localized: "Delete everything the assistant remembers about this server?", bundle: LanguageSettings.currentBundle),
                isPresented: $confirmsDeleteAll
            ) {
                Button(String(localized: "Cancel", bundle: LanguageSettings.currentBundle), role: .cancel) {}
                Button(String(localized: "Delete All", bundle: LanguageSettings.currentBundle), role: .destructive) {
                    facts = []
                    Task {
                        try? await memoryService.deleteAll(for: serverID)
                        await load()
                    }
                }
            }
        }
        .task {
            await load()
            isLearning = await memoryService.isLearning(for: serverID)
            guard isLearning else { return }
            await memoryService.finishLearning(for: serverID)
            isLearning = false
            await load()
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label(String(localized: "Nothing saved yet", bundle: LanguageSettings.currentBundle), systemImage: "bookmark")
        } description: {
            Text(String(localized: "Ask the assistant to remember something about this server, and it will show up here.", bundle: LanguageSettings.currentBundle))
        }
        .listRowBackground(Color.clear)
    }

    private func row(_ entry: MemoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.content)
                .textSelection(.enabled)
            HStack(spacing: 6) {
                Text(entry.createdAt.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(LanguageSettings.currentLocale)))
                if entry.source == .user {
                    Text(verbatim: "·")
                    Text(String(localized: "Saved at your request", bundle: LanguageSettings.currentBundle))
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func load() async {
        facts = ((try? await memoryService.facts(for: serverID)) ?? []).reversed()
    }

    private func delete(_ entries: [MemoryEntry]) {
        // 先从列表里拿掉，滑动删除的动画才不会弹回来
        facts?.removeAll { entry in entries.contains { $0.id == entry.id } }
        Task {
            try? await memoryService.delete(entries)
            await load()
        }
    }
}
