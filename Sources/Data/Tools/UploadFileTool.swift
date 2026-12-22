/// 文件说明：UploadFileTool，将用户从本地设备选择的文件通过 SFTP 上传到远端服务器。
import Foundation

/// UploadFileTool：
/// 接收 AI 指定的文件名和远端路径，从内部注入的 `_attachments` 中取出对应文件数据，
/// 分块 SFTP 写入到远端，并实时回报上传进度。
nonisolated struct UploadFileTool: ToolProtocol, @unchecked Sendable {
    let name = "upload_file"
    let description = "Upload a file from the user's device to the remote server via SFTP. The file data is provided by the client from the user's selected attachments. Use this when the user attaches files and asks to upload them."

    let parametersSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "filename": [
                "type": "string",
                "description": "The name of the file to upload (must match one of the user's attached files)",
            ] as [String: String],
            "remote_path": [
                "type": "string",
                "description": "The full destination path on the remote server including filename (e.g. /home/user/docs/report.xlsx)",
            ] as [String: String],
        ] as [String: Any],
        "required": ["filename", "remote_path"],
    ]

    /// 文件上传属于状态变更操作，需用户确认。
    func validateSafety(arguments: [String: Any]) -> SafetyLevel {
        .needsConfirmation
    }

    /// 大文件加慢网络可能要传很久，按每秒至少 32 KB 估算。
    func executionTimeLimit(arguments: [String: Any]) -> TimeInterval {
        let attachments = arguments["_attachments"] as? [FileAttachment] ?? []
        let size = attachments.first { $0.fileName == arguments["filename"] as? String }?.data.count ?? 0
        return max(120, TimeInterval(size) / (32 * 1024))
    }

    func execute(arguments: [String: Any], sshClient: SSHClientProtocol) async throws -> ToolExecutionResult {
        try await execute(arguments: arguments, sshClient: sshClient, onOutput: { _ in })
    }

    func execute(
        arguments: [String: Any],
        sshClient: SSHClientProtocol,
        onOutput: @escaping @Sendable (String) async -> Void
    ) async throws -> ToolExecutionResult {
        let (fileName, remotePath, attachments) = try extractParams(arguments)
        guard let attachment = attachments.first(where: { $0.fileName == fileName }) else {
            return ToolExecutionResult(
                output: "Error: File '\(fileName)' not found in user's attachments. Available files: \(attachments.map(\.fileName).joined(separator: ", "))",
                isSuccess: false
            )
        }

        let startTime = Date()
        await onOutput("Uploading \(fileName) (\(attachment.formattedSize))...")
        try await sshClient.sftpWriteFileChunked(
            path: remotePath,
            data: attachment.data,
            chunkSize: 256 * 1024
        ) { bytesWritten, totalBytes in
            let percent = Int(Double(bytesWritten) / Double(max(totalBytes, 1)) * 100)
            await onOutput("Uploading \(fileName): \(percent)% (\(Self.speed(bytesWritten, since: startTime)))")
        }

        let size = try await sshClient.sftpFileSize(path: remotePath)
        return ToolExecutionResult(
            output: "Uploaded '\(fileName)' to \(remotePath) successfully (\(size) bytes, \(Self.speed(Int64(size), since: startTime)))"
        )
    }

    private static func speed(_ bytes: Int64, since start: Date) -> String {
        let perSecond = Double(bytes) / max(Date().timeIntervalSince(start), 0.001)
        return ByteCountFormatter.string(fromByteCount: Int64(perSecond), countStyle: .file) + "/s"
    }

    /// 从 arguments 中提取参数和内部注入的附件数据。
    private func extractParams(_ arguments: [String: Any]) throws -> (String, String, [FileAttachment]) {
        guard let fileName = arguments["filename"] as? String else {
            throw ToolError.missingParameter("filename")
        }
        guard let remotePath = arguments["remote_path"] as? String else {
            throw ToolError.missingParameter("remote_path")
        }
        guard let attachments = arguments["_attachments"] as? [FileAttachment] else {
            throw ToolError.invalidArguments("No file attachments available. The user needs to attach files before uploading.")
        }
        return (fileName, remotePath, attachments)
    }
}
