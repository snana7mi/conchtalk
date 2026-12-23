/// 文件说明：MemoryModel，1.1.0 及更早版本的整段记忆，已经不用。
import Foundation
import SwiftData

/// MemoryModel：
/// 不再读写，记忆改由 `MemoryEntryModel` 保存。留着是为了不改动数据库的结构：打不开的数据库会被删掉重建。
@Model
final class MemoryModel {
    @Attribute(.unique) var serverID: UUID
    var id: UUID
    var content: String
    var updatedAt: Date

    var modifiedAt: Date = Date()
    var isDeleted: Bool = false

    init(id: UUID = UUID(), serverID: UUID, content: String, updatedAt: Date = Date()) {
        self.id = id
        self.serverID = serverID
        self.content = content
        self.updatedAt = updatedAt
    }
}
