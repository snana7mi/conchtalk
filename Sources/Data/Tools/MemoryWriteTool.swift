/// 文件说明：MemoryWriteTool，用户要求记住、更正或忘掉某件事时使用的工具。
import Foundation

/// MemoryWriteTool：
/// 只在用户提出要求时使用；对话里发现的其他事实由 `MemoryService.learn` 自动整理。
/// 只改动 App 自己的记忆，不碰服务器，并且聊天里看得到这一步，所以不需要审批。
nonisolated struct MemoryWriteTool: ToolProtocol, @unchecked Sendable {
    static let toolName = "memory_write"
    let name = MemoryWriteTool.toolName
    let description = """
    Save, correct or forget a fact about this server for later conversations. Call it when the user asks you to remember, change or forget something. \
    Do not call it on your own for things you find out while working. \
    Never tell the user that something is remembered for later unless this call succeeded.
    """

    private let serverID: UUID
    private let memoryService: MemoryService

    init(serverID: UUID, memoryService: MemoryService) {
        self.serverID = serverID
        self.memoryService = memoryService
    }

    let parametersSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "content": [
                "type": "string",
                "description": "The fact to save: one sentence that is complete on its own, in the user's language, written as a fact and not as an order. Never include passwords, keys or tokens. Leave out to only forget something.",
            ] as [String: String],
            "forget": [
                "type": "array",
                "items": ["type": "string"],
                "description": "IDs, shown in brackets in the Memory section, of saved facts to delete: the old version when correcting a fact, or what the user wants forgotten.",
            ] as [String: Any],
            "explanation": [
                "type": "string",
                "description": "A brief explanation of what you are saving or forgetting",
            ] as [String: String],
        ] as [String: Any],
        "required": ["explanation"],
    ]

    func validateSafety(arguments: [String: Any]) -> SafetyLevel { .safe }

    func execute(arguments: [String: Any], sshClient: SSHClientProtocol) async throws -> ToolExecutionResult {
        let content = (arguments["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let references = arguments["forget"] as? [String] ?? []
        guard !content.isEmpty || !references.isEmpty else { throw ToolError.missingParameter("content") }
        do {
            guard !content.isEmpty else {
                let forgotten = try await memoryService.forget(references, for: serverID, source: .user)
                return ToolExecutionResult(output: "Forgotten:\n" + forgotten.map { "- \($0.content)" }.joined(separator: "\n"))
            }
            let entry = try await memoryService.remember(content, for: serverID, source: .user, forgetting: references)
            return ToolExecutionResult(output: "Saved as [\(entry.reference)]. Later conversations about this server will see it.")
        } catch let error as MemoryError {
            return ToolExecutionResult(output: "NOT SAVED: \(error.localizedDescription)", isSuccess: false)
        }
    }
}
