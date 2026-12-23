/// 文件说明：MemoryEntryModel，定义单条记忆条目在 SwiftData 中的持久化结构。
import Foundation
import SwiftData

/// MemoryEntryModel：
/// 长期记忆里的一条事实，通过 serverID 关联服务器。
@Model
final class MemoryEntryModel {
    @Attribute(.unique) var id: UUID
    /// 关联的服务器 ID。
    var serverID: UUID
    /// 记忆内容文本。
    var content: String
    /// 1.1.0 用来检索的标签和实体，现在不再检索。留着是为了不改动已有数据库的结构，`tags` 改作 `isUnwanted` 的存放处。
    var tags: [String]
    var entities: [String]
    /// 创建时间。
    var createdAt: Date
    /// `MemoryEntry.Source`。1.1.0 写入的是别的值，都算自动整理的。
    var source: String

    var modifiedAt: Date = Date()
    var isDeleted: Bool = false

    init(
        id: UUID = UUID(),
        serverID: UUID,
        content: String,
        createdAt: Date,
        source: String
    ) {
        self.id = id
        self.serverID = serverID
        self.content = content
        self.tags = []
        self.entities = []
        self.createdAt = createdAt
        self.source = source
    }

    /// 用户删掉的内容。那段对话里可能还说到它，自动整理时不能再记回来。
    var isUnwanted: Bool {
        get { tags == [Self.unwantedTag] }
        set { tags = newValue ? [Self.unwantedTag] : [] }
    }

    private static let unwantedTag = "deleted-by-user"

    /// 转换为领域层 `MemoryEntry` 实体。
    func toDomain() -> MemoryEntry {
        MemoryEntry(
            id: id,
            serverID: serverID,
            content: content,
            createdAt: createdAt,
            source: MemoryEntry.Source(rawValue: source) ?? .learned
        )
    }

    /// 从领域层 `MemoryEntry` 构建持久化模型。
    static func fromDomain(_ entry: MemoryEntry) -> MemoryEntryModel {
        MemoryEntryModel(
            id: entry.id,
            serverID: entry.serverID,
            content: entry.content,
            createdAt: entry.createdAt,
            source: entry.source.rawValue
        )
    }
}
