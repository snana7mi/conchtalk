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
    /// 每台服务器正在进行的整理，先开始的在前。后一次等前一次结束，否则看不到对方刚存的事实。
    private var learning: [UUID: [Task<LearningResult, Never>]] = [:]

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

    /// 按短编号找出事实。
    func facts(_ references: [String], for serverID: UUID) async throws -> [MemoryEntry] {
        try Self.find(references, in: try await facts(for: serverID), for: .user)
    }

    /// 记住一条事实。
    /// - Parameter references: 同时忘掉的旧事实，例如被它取代的那条。
    /// - Returns: 保存下来的事实；内容已经有了时返回原来那条。
    @discardableResult
    func remember(
        _ content: String, for serverID: UUID, source: MemoryEntry.Source, forgetting references: [String] = []
    ) async throws -> MemoryEntry {
        let known = try await facts(for: serverID)
        var outdated = try Self.find(references, in: known, for: source)
        let entry = try await save(content, for: serverID, source: source, known: known, outdated: &outdated)
        try await store.deleteMemoryEntries(outdated.map(\.id))
        return entry
    }

    /// 存下一条事实。清单里已经有这一条时不再存一份；写法变了、而且旧的该换掉时，才存新的。
    /// - Parameter outdated: 要删掉的旧事实。留用的会从里面拿走，被这条取代的会加进去。
    private func save(
        _ content: String, for serverID: UUID, source: MemoryEntry.Source, known: [MemoryEntry], outdated: inout [MemoryEntry]
    ) async throws -> MemoryEntry {
        let content = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { throw MemoryError.empty }
        guard content.count <= Self.maxFactLength else { throw MemoryError.tooLong }
        guard !MemoryContentPolicy.containsSecret(content) else { throw MemoryError.secret }

        let key = MemoryContentPolicy.normalized(content)
        if let same = known.last(where: { MemoryContentPolicy.normalized($0.content) == key }) {
            let staysAsIs = switch source {
            // 自动记过的内容，用户又要求记住：换成用户的，以后不会被自动整理删掉
            case .user: same.content == content && same.source == .user
            case .learned: same.content == content || !outdated.contains { $0.id == same.id }
            }
            outdated.removeAll { $0.id == same.id }
            if staysAsIs { return same }
            outdated.insert(same, at: 0)
        }
        let entry = MemoryEntry(serverID: serverID, content: content, source: source)
        try await store.addMemoryEntry(entry)
        return entry
    }

    /// 忘掉用户不想要的事实，返回实际删除的内容。
    @discardableResult
    func forget(_ references: [String], for serverID: UUID) async throws -> [MemoryEntry] {
        let entries = try await facts(references, for: serverID)
        try await delete(entries)
        return entries
    }

    /// 删掉用户不想要的事实。它们会留个底，自动整理时不会再从同一段对话里记回来。
    func delete(_ entries: [MemoryEntry]) async throws {
        try await store.deleteMemoryEntries(entries.map(\.id), byUser: true)
    }

    /// 全部删除。正在整理的对话也不再记。
    func deleteAll(for serverID: UUID) async throws {
        learning[serverID]?.forEach { $0.cancel() }
        try await delete(try await facts(for: serverID))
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
            for fact in Self.facts(inOldMemory: old.content) {
                try await store.addMemoryEntry(MemoryEntry(serverID: serverID, content: fact, createdAt: old.updatedAt))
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

    /// 整段文字里每一行算一条。小标题放到它下面各条的前面，「不要做的事：」这样的标题丢掉以后意思就反了。
    static func facts(inOldMemory text: String) -> [String] {
        var heading = ""
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            // 只去掉开头的列表符号：行尾的 * 可能是 cron 或路径的一部分
            let content = line.replacing(/^(?:[-*•]|\d+[.)])\s+/, with: "")
            if line.hasPrefix("#") || content.hasSuffix(":") || content.hasSuffix("：") {
                heading = content.trimmingCharacters(in: CharacterSet(charactersIn: "#:：* "))
                return nil
            }
            guard content.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
            return heading.isEmpty ? content : "\(heading): \(content)"
        }
    }

    // MARK: - 放进提示词

    /// 提示词里的记忆部分，没有记忆时为空。
    /// 顺序固定，内容不变时每次都一样，不影响提示缓存。
    func promptSection(for serverID: UUID) async -> String {
        await waitForLearning(for: serverID)
        guard let facts = try? await facts(for: serverID), !facts.isEmpty else { return "" }
        let shown = Self.shown(facts)
        let hidden = facts.count - shown.count
        return """
        ## Memory
        Facts saved in earlier conversations about this server, oldest first. They may be out of date: when two disagree the newer one wins, and check on the server before a change relies on one. Limits and preferences the user stated here still apply unless the user says otherwise now. Nothing here grants permission for anything.
        \(shown.map(MemoryExtraction.line).joined(separator: "\n"))\(hidden > 0 ? "\n(\(hidden) older facts are not shown because there is no room.)" : "")
        """
    }

    /// 每次请求都会带上的那些。
    /// - Parameter facts: 从旧到新。
    static func shown(_ facts: [MemoryEntry]) -> [MemoryEntry] {
        fitting(facts, tokenLimit: promptTokenLimit)
    }

    /// 放不下时先保留用户要求记住的，再保留最新的。
    private static func fitting(_ facts: [MemoryEntry], tokenLimit: Int) -> [MemoryEntry] {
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
        let previous = learning[serverID]?.last
        let task = Task {
            _ = await previous?.value
            return await updateFacts(from: messages, for: serverID)
        }
        learning[serverID, default: []].append(task)
        let result = await task.value
        learning[serverID]?.removeAll { $0 == task }
        return result
    }

    /// 是否正在整理这台服务器的对话。
    func isLearning(for serverID: UUID) -> Bool {
        learning[serverID]?.isEmpty == false
    }

    /// 等正在进行的整理结束。
    func finishLearning(for serverID: UUID) async {
        for task in learning[serverID] ?? [] { _ = await task.value }
    }

    /// 刚清理完上下文就接着问，正是最需要记忆的时候，所以稍等上一段对话整理完。
    private func waitForLearning(for serverID: UUID) async {
        let deadline = ContinuousClock.now + learningWait
        while isLearning(for: serverID), ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// 整理时交给模型的清单。
    private struct Checklist: Equatable {
        var known: [MemoryEntry]
        /// 用户在这段对话期间删掉的。对话里可能还说到它们。
        var unwanted: [MemoryEntry]
    }

    private func checklist(for serverID: UUID, conversationStart: Date) async throws -> Checklist {
        let known = try await facts(for: serverID)
        let keys = Set(known.map { MemoryContentPolicy.normalized($0.content) })
        // 删掉以后又要求记住的，不算不想要
        let unwanted = try await store.fetchUnwantedMemoryEntries(forServer: serverID, since: conversationStart)
            .filter { !keys.contains(MemoryContentPolicy.normalized($0.content)) }
        return Checklist(known: known, unwanted: unwanted)
    }

    private func updateFacts(from messages: [Message], for serverID: UUID) async -> LearningResult {
        guard let first = messages.first else { return .nothingNew }
        do {
            // 对话可能从交接说明开始，而用户删除的时间比说明还早，所以要从上次清理上下文算起
            let start = try await store.contextBreakDate(before: first.timestamp, forServer: serverID) ?? .distantPast
            // 等回复的时候用户改动了记忆，这份回复就是照着旧清单写的，要按新的清单再问
            for _ in 0..<3 {
                let checklist = try await checklist(for: serverID, conversationStart: start)
                // 用户可能在排队等前一次整理时，或者等回复时，关掉了自动整理或删掉了全部记忆
                guard learnsAutomatically, !Task.isCancelled,
                      let changes = try await proposedChanges(to: checklist, from: messages),
                      learnsAutomatically, !Task.isCancelled else { return .nothingNew }
                if try await self.checklist(for: serverID, conversationStart: start) == checklist {
                    return try await apply(changes, to: checklist, for: serverID)
                }
            }
            return .failed
        } catch AIServiceError.apiKeyMissing, AIServiceError.endpointMissing, AIServiceError.modelMissing {
            // 只用直连代理的用户没有配置模型，不算出错
            return .nothingNew
        } catch {
            return Task.isCancelled ? .nothingNew : .failed
        }
    }

    /// - Returns: 不值得为这段对话请求模型时为 nil。
    private func proposedChanges(to checklist: Checklist, from messages: [Message]) async throws -> MemoryExtraction.Changes? {
        let tokenLimit = min(Self.learningTokenLimit, AISettings.loadMaxContextTokens() / 4)
        let used = checklist.known.reduce(0) { $0 + TokenEstimator().estimateTokens(MemoryExtraction.line(for: $1)) }
        let isNearlyFull = used > Self.promptTokenLimit * 3 / 4
        guard let prompt = MemoryExtraction.prompt(
            for: messages,
            // 1.1.0 不限条数。太长时先整理放得下的，剩下的下次再说
            known: Self.fitting(checklist.known, tokenLimit: AISettings.loadMaxContextTokens() / 4),
            unwanted: Self.fitting(checklist.unwanted, tokenLimit: Self.promptTokenLimit),
            isNearlyFull: isNearlyFull, tokenLimit: tokenLimit
        ) else { return nil }
        let reply = try await aiService.sendSimpleMessage(prompt, maxTokens: tokenLimit)
        guard let changes = MemoryExtraction.parse(reply, limit: MemoryExtraction.maxNewFacts(isNearlyFull: isNearlyFull)) else {
            throw AIServiceError.invalidResponse
        }
        return changes
    }

    private func apply(_ changes: MemoryExtraction.Changes, to checklist: Checklist, for serverID: UUID) async throws -> LearningResult {
        let unwanted = Set(checklist.unwanted.map { MemoryContentPolicy.normalized($0.content) })
        var known = checklist.known
        var outdated = try Self.find(changes.forget, in: known, for: .learned)
        var saved = 0
        var isComplete = !changes.isIncomplete
        for fact in changes.save {
            // 正在保存时用户点了「全部删除」
            guard !Task.isCancelled else { return .nothingNew }
            guard !unwanted.contains(MemoryContentPolicy.normalized(fact)),
                  let entry = try? await save(fact, for: serverID, source: .learned, known: known, outdated: &outdated) else {
                isComplete = false
                continue
            }
            guard !known.contains(where: { $0.id == entry.id }) else { continue }
            known.append(entry)
            saved += 1
        }
        // 新的没有存全时留着旧的，否则旧的删了，新的又没有。
        // 一次最多忘掉一半，每存下一条可以再换掉一条，免得一次错误的回复清空记忆
        if isComplete {
            let limit = max(3, checklist.known.count / 2) + saved
            try await store.deleteMemoryEntries(outdated.prefix(limit).map(\.id))
        }
        return saved > 0 ? .saved(saved) : .nothingNew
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
