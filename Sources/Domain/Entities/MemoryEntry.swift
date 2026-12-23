/// 文件说明：MemoryEntry，长期记忆里的一条事实。
import Foundation

/// MemoryEntry：
/// 关于一台服务器的一句话，例如某个服务的端口，或者用户的要求。以后的对话都能看到。
nonisolated struct MemoryEntry: Identifiable, Sendable, Equatable {
    /// Source：是谁决定要记住的。
    enum Source: String, Sendable {
        /// 用户明确要求记住。
        case user
        /// 对话结束时自动整理出来的。
        case learned
    }

    let id: UUID
    /// 关联的服务器 ID。
    var serverID: UUID
    var content: String
    var createdAt: Date
    var source: Source

    /// 给模型看的短编号，用来指明要忘掉哪一条。
    var reference: String { id.uuidString.prefix(6).lowercased() }

    init(id: UUID = UUID(), serverID: UUID, content: String, createdAt: Date = Date(), source: Source = .learned) {
        self.id = id
        self.serverID = serverID
        self.content = content
        self.createdAt = createdAt
        self.source = source
    }
}
