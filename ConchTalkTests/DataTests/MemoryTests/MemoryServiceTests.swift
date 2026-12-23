/// 文件说明：MemoryServiceTests，验证长期记忆的保存、忘掉、自动整理和放进提示词的内容。
import Foundation
import SwiftData
import Testing
@testable import ConchTalk

@Suite("MemoryService")
@MainActor
struct MemoryServiceTests {
    private let serverID = UUID()
    private let aiService = MockAIService()
    private let store: SwiftDataStore
    private let memory: MemoryService
    private let conversation = [Message(role: .user, content: "Where does the app run?"), Message(role: .assistant, content: "On port 3020.")]

    init() throws {
        store = try ChatViewModelTestSupport.makeInMemoryStore()
        memory = MemoryService(
            store: store, aiService: aiService,
            defaults: try #require(UserDefaults(suiteName: "memory-\(UUID().uuidString)")), learningWait: .milliseconds(300)
        )
    }

    private func contents() async throws -> [String] {
        try await memory.facts(for: serverID).map(\.content)
    }

    private func reply(save: [String] = [], forget: [String] = []) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: ["save": save, "forget": forget]), as: UTF8.self)
    }

    // MARK: - 清单

    @Test("记住的内容按时间排列，重复的只留一条，各台服务器互不影响")
    func remembers() async throws {
        try await memory.remember("  App runs on port 3017. ", for: serverID, source: .user)
        try await memory.remember("Nginx config is /etc/nginx/app.conf", for: serverID, source: .learned)
        try await memory.remember("app runs on port 3017", for: serverID, source: .learned)
        #expect(try await contents() == ["App runs on port 3017.", "Nginx config is /etc/nginx/app.conf"])
        #expect(try await memory.facts(for: UUID()).isEmpty)
    }

    @Test("更正时旧的那条换成新的")
    func corrects() async throws {
        let old = try await memory.remember("App runs on port 3017", for: serverID, source: .user)
        try await memory.remember("App runs on port 3020", for: serverID, source: .user, forgetting: ["[\(old.reference)]"])
        #expect(try await contents() == ["App runs on port 3020"])
    }

    @Test("自动记过的内容，用户又要求记住：算用户的")
    func promotes() async throws {
        try await memory.remember("App runs on port 3017", for: serverID, source: .learned)
        try await memory.remember("App runs on port 3017", for: serverID, source: .user)
        #expect(try await memory.facts(for: serverID).map(\.source) == [.user])
    }

    @Test("不能保存的内容说明原因，要被取代的旧内容还在")
    func refuses() async throws {
        let old = try await memory.remember("The database runs on db.internal", for: serverID, source: .user)
        for (text, error) in [("  ", MemoryError.empty), (String(repeating: "x", count: 501), .tooLong), ("数据库密码是 hunter2xyz", .secret)] {
            await #expect(throws: error) { try await memory.remember(text, for: serverID, source: .user, forgetting: [old.reference]) }
        }
        await #expect(throws: MemoryError.unknownReference("ffffff0")) { try await memory.forget(["ffffff0"], for: serverID, source: .user) }
        #expect(try await contents() == ["The database runs on db.internal"])
    }

    @Test("忘掉以后不再出现")
    func forgets() async throws {
        let entry = try await memory.remember("App runs on port 3017", for: serverID, source: .learned)
        #expect(try await memory.forget([entry.reference], for: serverID, source: .user).map(\.content) == ["App runs on port 3017"])
        #expect(try await contents().isEmpty)
        #expect(await memory.promptSection(for: serverID).isEmpty)
    }

    @Test("1.1.0 的数据：整段记忆拆成一条条，去掉重复和密码")
    func upgradesOldData() async throws {
        let context = ModelContext(store.modelContainer)
        context.insert(MemoryModel(
            serverID: serverID, content: "## Services\n- Nginx listens on 8443\n- 数据库密码：hunter2xyz\nNotes:\n* App runs on port 3017",
            updatedAt: Date(timeIntervalSince1970: 2_000)
        ))
        for (index, text) in ["App runs on port 3017", "Backups run at 02:00", "backups run at 02:00."].enumerated() {
            context.insert(MemoryEntryModel(serverID: serverID, content: text, createdAt: Date(timeIntervalSince1970: Double(index)), source: "conversation"))
        }
        try context.save()

        let facts = try await memory.facts(for: serverID)
        #expect(Set(facts.map(\.content)) == ["Nginx listens on 8443", "App runs on port 3017", "backups run at 02:00."])
        #expect(facts.count == 3)
        #expect(facts.allSatisfy { $0.source == .learned })
        #expect(try await store.fetchMemory(forServer: serverID) == nil)
    }

    // MARK: - 放进提示词

    @Test("提示词里从旧到新列出全部事实，内容不变时每次都一样")
    func promptSection() async throws {
        #expect(await memory.promptSection(for: serverID).isEmpty)
        let first = try await memory.remember("应用在 3017 端口", for: serverID, source: .learned)
        let second = try await memory.remember("只能在晚上 11 点以后重启", for: serverID, source: .user)
        let section = await memory.promptSection(for: serverID)
        let lines = section.split(separator: "\n").suffix(2)
        #expect(lines.first?.hasPrefix("- [\(first.reference)] ") == true)
        #expect(lines.first?.hasSuffix(": 应用在 3017 端口") == true)
        #expect(lines.last?.hasSuffix(", saved at the user's request: 只能在晚上 11 点以后重启") == true)
        #expect(lines.last?.contains(second.reference) == true)
        #expect(await memory.promptSection(for: serverID) == section)
    }

    @Test("放不下时先保留用户要求记住的，再保留最新的，并说明少了几条")
    func promptSectionIsLimited() async throws {
        try await memory.remember("KEEP-ME " + String(repeating: "u", count: 400), for: serverID, source: .user)
        for index in 0..<30 { try await memory.remember("fact-\(index)- " + String(repeating: "x", count: 400), for: serverID, source: .learned) }
        let section = await memory.promptSection(for: serverID)
        #expect(TokenEstimator().estimateTokens(section) < MemoryService.promptTokenLimit + 300)
        #expect(section.contains("KEEP-ME"))
        #expect(section.contains("fact-29-"))
        #expect(!section.contains("fact-0-"))
        let shown = section.components(separatedBy: "\n- [").count - 1
        #expect(section.contains("(\(31 - shown) older facts are not shown"))
    }

    // MARK: - 自动整理

    @Test("整理时能看到已有的事实，新的换掉旧的")
    func learns() async throws {
        let old = try await memory.remember("App runs on port 3017", for: serverID, source: .learned)
        aiService.simpleMessageResult = try reply(save: ["App runs on port 3020"], forget: [old.reference])
        #expect(await memory.learn(from: conversation, for: serverID) == .saved(1))
        #expect(try await contents() == ["App runs on port 3020"])
        let prompt = try #require(aiService.callHistory.last?.message)
        #expect(prompt.contains("[\(old.reference)]"))
        #expect(prompt.contains("On port 3020."))
    }

    @Test("不会删掉用户要求记住的，一次也不会清空记忆")
    func learningIsLimited() async throws {
        var references = [try await memory.remember("Restart only after 23:00", for: serverID, source: .user).reference]
        for index in 0..<10 { references.append(try await memory.remember("fact \(index)", for: serverID, source: .learned).reference) }
        aiService.simpleMessageResult = try reply(forget: ["nothing"] + references)
        #expect(await memory.learn(from: conversation, for: serverID) == .nothingNew)
        let left = try await contents()
        #expect(left.contains("Restart only after 23:00"))
        #expect(left.count >= 6)
    }

    @Test("新的没存上时留着旧的")
    func keepsOldFactWhenNewOneIsRefused() async throws {
        let old = try await memory.remember("数据库在 db.internal", for: serverID, source: .learned)
        aiService.simpleMessageResult = try reply(save: ["数据库在 db.internal，密码是 hunter2xyz"], forget: [old.reference])
        #expect(await memory.learn(from: conversation, for: serverID) == .nothingNew)
        #expect(try await contents() == ["数据库在 db.internal"])
    }

    @Test("请求失败或回复读不懂时，记忆保持原样")
    func learningFailure() async throws {
        try await memory.remember("App runs on port 3017", for: serverID, source: .learned)
        aiService.simpleMessageResult = "I saved everything!"
        #expect(await memory.learn(from: conversation, for: serverID) == .failed)
        aiService.simpleMessageError = AIServiceError.invalidResponse
        #expect(await memory.learn(from: conversation, for: serverID) == .failed)
        aiService.simpleMessageError = AIServiceError.apiKeyMissing
        #expect(await memory.learn(from: conversation, for: serverID) == .nothingNew)
        #expect(try await contents() == ["App runs on port 3017"])
    }

    @Test("用户关掉自动整理后不再请求模型，用户要求记住的照常保存")
    func switchedOff() async throws {
        #expect(memory.learnsAutomatically)
        memory.learnsAutomatically = false
        #expect(await memory.learn(from: conversation, for: serverID) == .nothingNew)
        #expect(aiService.callHistory.isEmpty)
        try await memory.remember("App runs on port 3017", for: serverID, source: .user)
        #expect(await memory.promptSection(for: serverID).contains("3017"))
    }

    @Test("两次整理一前一后，后一次能看到前一次存下的内容")
    func learnsInTurn() async throws {
        let replies = LockedBox([try reply(save: ["First fact"]), try reply(save: ["Second fact"])])
        aiService.simpleMessageHandler = { _ in
            let reply = replies.withValue { $0.removeFirst() }
            try await Task.sleep(for: .milliseconds(50))
            return reply
        }
        async let first = memory.learn(from: conversation, for: serverID)
        try await Task.sleep(for: .milliseconds(10))
        async let second = memory.learn(from: conversation, for: serverID)
        #expect(await [first, second] == [.saved(1), .saved(1)])
        #expect(aiService.callHistory.last?.message?.contains("First fact") == true)
        #expect(try await contents() == ["First fact", "Second fact"])
    }

    @Test("清理上下文后马上提问：等整理完，但不会一直等")
    func waitsForLearning() async throws {
        let answer = try reply(save: ["App runs on port 3020"])
        for (delay, isIncluded) in [(100, true), (2_000, false)] {
            let id = UUID()
            aiService.simpleMessageHandler = { _ in
                try await Task.sleep(for: .milliseconds(delay))
                return answer
            }
            let learning = Task { await memory.learn(from: conversation, for: id) }
            try await Task.sleep(for: .milliseconds(20))
            #expect(await memory.promptSection(for: id).contains("3020") == isIncluded)
            learning.cancel()
        }
    }
}
