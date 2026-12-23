/// 文件说明：AgentSignInError，代理还没有在服务器上登录时，告诉用户怎么办。
import Foundation
@preconcurrency import ACPModel

/// AgentSignInError：
/// 代理要求先登录。App 不能替用户登录，只能说明去哪里登录、怎么登录。
nonisolated struct AgentSignInError: LocalizedError, Sendable {
    let type: AgentType
    /// 代理自己列出的登录方式。
    var methods: [AuthMethod] = []
    /// 代理自己的说法，常常只是一句 "Authentication required"。
    var detail: String?

    var errorDescription: String? {
        let bundle = LanguageSettings.currentBundle
        let name = type.displayName
        var lines: [String]
        if let command = type.signInCommand {
            lines = [String(localized: "\(name) is not signed in on this server. Run “\(command)” there, then connect again.", bundle: bundle)]
        } else {
            lines = [String(localized: "\(name) is not signed in on this server. Sign in there, then connect again.", bundle: bundle)]
            // 说明里常常就写着命令
            lines += methods.map { $0.description ?? $0.name }
        }
        if let detail, detail.caseInsensitiveCompare("Authentication required") != .orderedSame {
            lines.append(detail)
        }
        return lines.joined(separator: "\n")
    }
}
