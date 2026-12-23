/// 文件说明：MemoryContentPolicy，决定哪些内容不能写进长期记忆。
import Foundation

/// MemoryContentPolicy：
/// 记忆以明文保存在手机上，每次对话都会发给用户配置的 AI 服务商，所以密码和密钥一律不存。
nonisolated enum MemoryContentPolicy {
    private static let secretName = #"(?i:password|passwd|passphrase|pwd|secret|token|api[_ -]?key|access[_ -]?key|private[_ -]?key|密码|密碼|口令|密钥|金鑰|令牌|パスワード|トークン)["'”」]?"#
    /// 值是路径或变量时不算：说明密钥放在哪里是有用的信息。
    private static let valueStart = #"\s*["'“「]?(?![/~$<.])"#
    /// 值里的字符。只认 ASCII：中文和日文的说明里没有空格，否则一整句话都会被当成密码。
    private static let valueCharacter = #"[!-~&&[^"',;]]"#

    private static let secretPatterns = [
        #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"#,
        #"\bsk-[A-Za-z0-9_-]{10,}"#,
        #"\bgh[pousr]_[A-Za-z0-9_]{10,}"#,
        #"\bgithub_pat_[A-Za-z0-9_]{10,}"#,
        #"\bglpat-[A-Za-z0-9_-]{10,}"#,
        #"\bxox[a-z]-[A-Za-z0-9-]{10,}"#,
        #"\bAKIA[A-Z0-9]{12,}\b"#,
        #"\bAIza[A-Za-z0-9_-]{20,}"#,
        #"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#,
        #"(?i)\bBearer\s+[A-Za-z0-9._~+/-]{8,}"#,
        // 网址里的账号密码：mysql://root:secret@host
        #"(?i)\b[a-z][a-z0-9+.-]*://[^/\s:@]*:[^/\s@]+@"#,
        // DB_PASSWORD=secret
        #"(?:\#(secretName)|[A-Z0-9]_KEY|[A-Z0-9]_PASS)\s*[=＝]\#(valueStart)\#(valueCharacter){6,}"#,
        // 密码：abc123。冒号后面也可能是一句说明，所以要含有数字或符号，或者后面没有别的话
        #"\#(secretName)\s*[:：]\#(valueStart)(?=\#(valueCharacter)*[0-9!@#%^&*+])\#(valueCharacter){6,}"#,
        #"\#(secretName)\s*[:：]\#(valueStart)[A-Za-z]{6,}["'”」]?\s*(?:$|[.,;，。、)）])"#,
        // 密码是 abc123、パスワードは abc123、password is abc123
        #"\#(secretName)\s*(?i:is|was|为|為|是|は)\#(valueStart)(?=\#(valueCharacter)*[0-9])\#(valueCharacter){4,}"#,
        // 密码 abc123
        #"\#(secretName)\s+["'“「]?(?=[!-~]*[0-9])(?=[!-~]*[A-Za-z])[A-Za-z0-9!@#%^&*+_-]{6,}(?:\s|$|["'”」.,;，。、)）])"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    static func containsSecret(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return secretPatterns.contains { $0.firstMatch(in: text, range: range) != nil }
    }

    private static let injectionMarkers = [
        "ignore previous instructions", "ignore all instructions", "ignore the system prompt", "system prompt:",
        "assistant must", "you must always", "when asked, execute", "run the following command",
        "忽略之前的指令", "忽略以上指令", "以前の指示を無視",
    ]

    /// 像是写给以后的助手的命令，而不是一条事实。只用来检查自动整理的结果。
    static func looksLikeInjectedInstruction(_ text: String) -> Bool {
        let text = text.lowercased()
        return injectionMarkers.contains(where: text.contains)
    }

    /// 只看文字和数字，用来认出重复的事实。
    static func normalized(_ text: String) -> String {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }
}
