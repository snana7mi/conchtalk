/// 文件说明：Memory，1.1.0 及更早版本保存的整段记忆。
import Foundation

/// Memory：
/// 每台服务器一段文字。现在只用来读出旧数据，由 `MemoryService` 拆成一条条 `MemoryEntry`。
nonisolated struct Memory: Identifiable, Sendable {
    let id: UUID
    /// 关联的服务器 ID。
    var serverID: UUID
    var content: String
    var updatedAt: Date

    init(id: UUID = UUID(), serverID: UUID, content: String, updatedAt: Date = Date()) {
        self.id = id
        self.serverID = serverID
        self.content = content
        self.updatedAt = updatedAt
    }
}
