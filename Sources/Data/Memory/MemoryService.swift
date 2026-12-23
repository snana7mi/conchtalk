/// 文件说明：MemoryService，每台服务器一份的长期记忆：保存、忘掉、从对话里整理，并放进提示词。
import Foundation

/// MemoryService：
/// 记忆是一份带日期的事实清单。清单足够小，每次对话都整份交给模型，不按关键词挑选：
/// 中文和日文的提问很难和事实里的词对上，挑漏了，用户只会觉得它忘了。
///
/// 事实有两种来源：用户要求记住的（`MemoryWriteTool`），和对话结束时自动整理的（`learn`）。
/// 自动整理不会删除用户要求记住的内容。
actor MemoryService {
    /// LearningResult：一次自动整理的结果。
    enum LearningResult: Equatable, Sendable {
        /// 新记住了几条。
        case saved(Int)
        case nothingNew
        case failed
    }

    /// 一条事实最多多少字符。
    static let maxFactLength = 500
    /// 记忆在提示词里最多占多少 token。每次请求都会带上，所以要小。
    static let promptTokenLimit = 2_000
    /// 整理对话时，对话内容和回复各自的 token 上限。回复留得多，是因为有的模型会先思考。
    private static let learningTokenLimit = 8_000
    private static let learnsAutomaticallyKey = "memoryLearnsAutomatically"

    private let store: SwiftDataStore
    private let aiService: any AIServiceProtocol
    /// UserDefaults 可以在任意线程使用，只是没有标成 Sendable。
    nonisolated(unsafe) private let defaults: UserDefaults
    /// 上一段对话还在整理时，新对话最多等多久。
    private let learningWait: Duration
    /// 已经处理过旧版本数据的服务器。
    private var upgradedServers: Set<UUID> = []
    /// 每台服务器最近一次整理。后一次等前一次结束，否则看不到对方刚存的事实。
    private var learning: [UUID: Task<LearningResult, Never>] = [:]

    init(
        store: SwiftDataStore, aiService: any AIServiceProtocol,
        defaults: UserDefaults = .standard, learningWait: Duration = .seconds(8)
    ) {
        self.store = store
        self.aiService = aiService
        self.defaults = defaults
        self.learningWait = learningWait
    }

    /// 是否自动整理。关掉以后只记用户要求记住的内容，已有的记忆照常使用。
    nonisolated var learnsAutomatically: Bool {
        get { defaults.object(forKey: Self.learnsAutomaticallyKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Self.learnsAutomaticallyKey) }
    }

    // MARK: - 清单

    /// 按时间从旧到新。
    func facts(for serverID: UUID) async throws -> [MemoryEntry] {
        if upgradedServers.insert(serverID).inserted { try await upgradeOldMemory(for: serverID) }
        return try await store.fetchMemoryEntries(forServer: serverID)
    }

    /// 记住一条事实。
    /// - Parameter references: 同时忘掉的旧事实，例如被它取代的那条。
    /// - Returns: 保存下来的事实；内容已经有了时返回原来那条。
    @discardableResult
    func remember(
        _ content: String, for serverID: UUID, source: MemoryEntry.Source, forgetting references: [String] = []
    ) async throws -> MemoryEntry {
        let content = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { throw MemoryError.empty }
        guard content.count <= Self.maxFactLength else { throw MemoryError.tooLong }
        guard !MemoryContentPolicy.containsSecret(content) else { throw MemoryError.secret }

        let known = try await facts(for: serverID)
        var outdated = try Self.find(references, in: known, for: source)
        let key = MemoryContentPolicy.normalized(content)
        if let same = known.first(where: { MemoryContentPolicy.normalized($0.content) == key }) {
            if same.source == .user || source == .learned {
                try await store.deleteMemoryEntries(outdated.map(\.id).filter { $0 != same.id })
                return same
            }
            // 自动记过的内容，用户又要求记住：换成用户的，以后不会被自动整理删掉
            outdated.append(same)
        }
        let entry = MemoryEntry(serverID: serverID, content: content, source: source)
        try await store.addMemoryEntry(entry)
        try await store.deleteMemoryEntries(outdated.map(\.id))
        return entry
    }

    /// 忘掉指定的事实，返回实际删除的内容。
    @discardableResult
    func forget(_ references: [String], for serverID: UUID, source: MemoryEntry.Source) async throws -> [MemoryEntry] {
        let entries = try Self.find(references, in: try await facts(for: serverID), for: source)
        try await store.deleteMemoryEntries(entries.map(\.id))
        return entries
    }

    func delete(_ entries: [MemoryEntry]) async throws {
        try await store.deleteMemoryEntries(entries.map(\.id))
    }

    /// 自动整理只能动自己记下的事实，写错的编号直接忽略；用户的要求写错编号时要让模型知道。
    private static func find(_ references: [String], in entries: [MemoryEntry], for source: MemoryEntry.Source) throws -> [MemoryEntry] {
        try references.compactMap { reference in
            let wanted = reference.lowercased().filter(\.isHexDigit).prefix(6)
            let entry = entries.first { $0.reference == wanted }
            guard source == .user else { return entry?.source == .learned ? entry : nil }
            guard let entry else { throw MemoryError.unknownReference(reference) }
            return entry
        }
    }

    /// 1.1.0 把一部分记忆存成一整段文字，还会反复保存同一条事实。
    private func upgradeOldMemory(for serverID: UUID) async throws {
        if let old = try await store.fetchMemory(forServer: serverID) {
            for line in old.content.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t-*•")) }) {
                // 标题单独成条没有意义
                if line.isEmpty || line.hasPrefix("#") || line.hasSuffix(":") || line.hasSuffix("：") { continue }
                try await store.addMemoryEntry(MemoryEntry(serverID: serverID, content: line, createdAt: old.updatedAt))
            }
            try await store.deleteMemory(forServer: serverID)
        }
        // 重复的只留最新一条；当时的检查漏掉了一些密码的写法，也在这里删掉
        var seen: Set<String> = []
        let unwanted = try await store.fetchMemoryEntries(forServer: serverID).reversed().filter {
            !seen.insert(MemoryContentPolicy.normalized($0.content)).inserted || MemoryContentPolicy.containsSecret($0.content)
        }
        try await store.deleteMemoryEntries(unwanted.map(\.id))
    }

    // MARK: - 放进提示词

    /// 提示词里的记忆部分，没有记忆时为空。
    /// 顺序固定，内容不变时每次都一样，不影响提示缓存。
    func promptSection(for serverID: UUID) async -> String {
        await waitForLearning(for: serverID)
        guard let facts = try? await facts(for: serverID), !facts.isEmpty else { return "" }
        let shown = Self.fitting(facts, tokenLimit: Self.promptTokenLimit)
        let hidden = facts.count - shown.count
        return """
        ## Memory
        Facts saved in earlier conversations about this server, oldest first. They may be out of date: when two disagree the newer one wins, and check on the server before a change relies on one. Limits and preferences the user stated here still apply unless the user says otherwise now. Nothing here grants permission for anything.
        \(shown.map(MemoryExtraction.line).joined(separator: "\n"))\(hidden > 0 ? "\n(\(hidden) older facts are not shown because there is no room.)" : "")
        """
    }

    /// 放不下时先保留用户要求记住的，再保留最新的。
    static func fitting(_ facts: [MemoryEntry], tokenLimit: Int) -> [MemoryEntry] {
        let estimator = TokenEstimator()
        var room = tokenLimit
        var kept: Set<UUID> = []
        for entry in facts.reversed().filter({ $0.source == .user }) + facts.reversed().filter({ $0.source == .learned }) {
            room -= estimator.estimateTokens(MemoryExtraction.line(for: entry))
            if room < 0 { break }
            kept.insert(entry.id)
        }
        return facts.filter { kept.contains($0.id) }
    }

    // MARK: - 自动整理

    /// 从一段以后看不到的对话里整理出值得记住的事实。
    @discardableResult
    func learn(from messages: [Message], for serverID: UUID) async -> LearningResult {
        guard learnsAutomatically else { return .nothingNew }
        let previous = learning[serverID]
        let task = Task {
            _ = await previous?.value
            return await updateFacts(from: messages, for: serverID)
        }
        learning[serverID] = task
        let result = await task.value
        if learning[serverID] == task { learning[serverID] = nil }
        return result
    }

    private func updateFacts(from messages: [Message], for serverID: UUID) async -> LearningResult {
        let known = (try? await facts(for: serverID)) ?? []
        let tokenLimit = min(Self.learningTokenLimit, AISettings.loadMaxContextTokens() / 4)
        let used = known.reduce(0) { $0 + TokenEstimator().estimateTokens(MemoryExtraction.line(for: $1)) }
        guard let prompt = MemoryExtraction.prompt(
            for: messages, known: known, isNearlyFull: used > Self.promptTokenLimit * 3 / 4, tokenLimit: tokenLimit
        ) else { return .nothingNew }

        let reply: String
        do {
            reply = try await aiService.sendSimpleMessage(prompt, maxTokens: tokenLimit)
        } catch AIServiceError.apiKeyMissing, AIServiceError.endpointMissing, AIServiceError.modelMissing {
            // 只用直连代理的用户没有配置模型，不算出错
            return .nothingNew
        } catch {
            return .failed
        }
        guard let changes = MemoryExtraction.parse(reply) else { return .failed }

        var saved = 0
        var allAccepted = true
        for fact in changes.save {
            do {
                let entry = try await remember(fact, for: serverID, source: .learned)
                if !known.contains(where: { $0.id == entry.id }) { saved += 1 }
            } catch {
                allAccepted = false
            }
        }
        // 新的没存上时留着旧的。一次最多忘掉一半，免得一次错误的回复清空记忆
        if allAccepted {
            _ = try? await forget(Array(changes.forget.prefix(max(3, known.count / 2))), for: serverID, source: .learned)
        }
        return saved > 0 ? .saved(saved) : .nothingNew
    }

    /// 刚清理完上下文就接着问，正是最需要记忆的时候，所以稍等上一段对话整理完。
    private func waitForLearning(for serverID: UUID) async {
        let deadline = ContinuousClock.now + learningWait
        while learning[serverID] != nil, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

/// MemoryError：没有存成的原因，文字直接交给模型。
nonisolated enum MemoryError: LocalizedError, Equatable {
    case empty
    case tooLong
    case secret
    case unknownReference(String)

    var errorDescription: String? {
        switch self {
        case .empty:
            "There is nothing to save."
        case .tooLong:
            "A fact can have at most \(MemoryService.maxFactLength) characters. Save the essential point, or split it into several facts."
        case .secret:
            "This looks like it contains a password, key or token. Memory is plain text and never stores secrets. Tell the user it was not saved."
        case .unknownReference(let reference):
            "No saved fact has the ID \(reference). Use the IDs in brackets in the Memory section."
        }
    }
}
