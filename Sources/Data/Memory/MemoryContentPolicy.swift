/// 文件说明：MemoryContentPolicy，决定哪些内容不能写进长期记忆。
import Foundation

/// MemoryContentPolicy：
/// 记忆以明文保存在手机上，每次对话都会发给用户配置的 AI 服务商，所以密码和密钥一律不存。
nonisolated enum MemoryContentPolicy {
    // MARK: - 密码和密钥的写法

    private static func secretName(allowing secret: String = "secret") -> String {
        #"(?i:password|passwd|passphrase|pwd|secret[_ -]?key|\#(secret)|token|api[_ -]?key|access[_ -]?key|private[_ -]?key"#
            + #"|密码|密碼|口令|密钥|密鑰|金鑰|私钥|私鑰|令牌|パスワード|パスフレーズ|暗証番号|トークン|(?:API|アクセス|シークレット)キー)["'”」]?"#
    }

    /// 值到这里就结束了。后面还有字符的，例如 `7200sunny!`，仍然可能是密码。
    private static let end = #"(?![A-Za-z0-9!@#%^&*+_-])"#
    /// 跟在名字后面、但说明的是别的事情：放在哪里、哪个文件、哪种密钥、什么时候改的、多久过期、是否启用。
    private static let harmlessValue = [
        #"[/~$<.]"#,
        #"(?i:(?:[a-z0-9.-]*_)?(?:rsa|dsa|ecdsa|ed25519)(?:[-_][a-z0-9_.-]*|[0-9]*))\#(end)"#,
        #"(?i:[a-z0-9._-]+\.(?:pem|key|ppk|pub|p8|p12|pfx|crt|cer))\#(end)"#,
        // 后面紧跟着冒号这类符号时是带前缀的密钥，例如 `base64:3f8a…`
        #"(?i:base64|md5|sha-?(?:1|256|384|512)|aes-?(?:128|192|256)(?:-(?:gcm|cbc|ctr))?|[hrep]s(?:256|384|512)|x509|x25519|pkcs[0-9]{1,2}|oauth2|argon2(?:id|i|d)?)(?![:~/=])\#(end)"#,
        #"(?:19|20)[0-9]{2}(?:\s*年|[-/.][0-9]{1,2}(?:[-/.][0-9]{1,2})?\#(end))"#,
        #"[0-9]+[\s-]*(?i:s|sec|seconds?|min|minutes?|h|hours?|days?|weeks?|months?|years?|bits?|bytes?|chars?|characters?|digits?)\#(end)"#,
        #"[0-9]+[\s-]*(?:秒|分|小时|小時|時間|天|日|周|週|个月|個月|年|位|字符|文字|桁)"#,
        #"1Password|(?i:disabled|enabled|required|unknown|unchanged|rotated|expired|removed|optional)\#(end)"#,
    ].joined(separator: "|")
    private static let valueStart = #"\s*["'“「『`]?(?!\#(harmlessValue))"#
    /// 值里的字符。只认 ASCII：中文和日文的说明里没有空格，否则一整句话都会被当成密码。
    private static let valueCharacter = #"[!-~&&[^"',;]]"#
    private static let isVerb = #"(?i:\b(?:is|was|are)\b(?:\s+(?:now|still|currently)\b)?)|(?:现在|現在|目前|当前|仍然?|还|還|分别|分別)?(?:为|為|是)|は(?:現在)?"#
    /// 「改成」「已重置为」「を……に変更」
    private static let changedVerb = #"(?i:(?:(?:was|is|has been)\s+)?(?:now\s+)?(?:changed|set|reset|updated)\s+to\b)"#
        + #"|(?:已经?|已經)?(?:改|换|換|设|設|设置|設置|重设|重設|重置|更新|修改|更改|更换|更換|变更|變更)(?:成|为|為)了?|を"#
    /// 「密码（root）」「password for 10.0.0.5」：哪里的密码。
    private static let owner = #"(?:\s*[(（][^()（）\n]{1,40}[)）])?\s*(?:(?i:(?:for|of|on)\b)(?:[^.,;:，。；：\n]|\.(?=[A-Za-z0-9])){1,40}?)?"#
    /// 和密码写在一起的账号：「admin / abc123」「admin 和 abc123」。
    private static let account = #"[A-Za-z0-9._@-]+(?:[/／]|\s+[/／]\s+|\s*[、和与與と]\s*|\s+(?i:and)\s+)"#
    /// 固定格式的密钥从这里开始。中文和日文里它可以紧跟在别的字后面，`\b` 认不出来。
    private static let tokenStart = #"(?<![A-Za-z0-9_])"#

    private static let secretPatterns = [
        #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"#,
        #"\#(tokenStart)sk-[A-Za-z0-9_-]{10,}"#,
        #"\#(tokenStart)[rs]k_(?:live|test)_[A-Za-z0-9]{10,}"#,
        #"\#(tokenStart)gh[pousr]_[A-Za-z0-9_]{10,}"#,
        #"\#(tokenStart)github_pat_[A-Za-z0-9_]{10,}"#,
        #"\#(tokenStart)glpat-[A-Za-z0-9_-]{10,}"#,
        #"\#(tokenStart)xox[a-z]-[A-Za-z0-9-]{10,}"#,
        #"\#(tokenStart)AKIA[A-Z0-9]{12,}(?![A-Za-z0-9_])"#,
        #"\#(tokenStart)AIza[A-Za-z0-9_-]{20,}"#,
        #"\#(tokenStart)eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#,
        // Bearer 后面是一个普通的词时，说的是认证方式
        #"\#(tokenStart)(?i:Bearer)\s+(?=[A-Za-z0-9._~+/-]*(?:[0-9_~]|\.[A-Za-z0-9]))[A-Za-z0-9._~+/-]{8,}"#,
        // 网址里的账号密码：mysql://root:secret@host
        #"://[!-~&&[^/:@]]*:[!-~&&[^/@]]+@"#,
        // DB_PASSWORD=secret
        #"(?:\#(secretName())|[A-Z0-9]_PASS)\s*[=＝]\#(valueStart)\#(valueCharacter){6,}"#,
        // STRIPE_KEY=abc123。PARTITION_KEY=tenant_id 这样的不是密钥，所以要含有数字
        #"[A-Z0-9]_KEY\s*[=＝]\#(valueStart)(?=\#(valueCharacter)*[0-9])\#(valueCharacter){6,}"#,
        // 密码：abc123、密码是：abc123。冒号后面也可能是一句说明，所以要含有数字或符号，或者后面没有别的话
        #"(?:\#(secretName())|[A-Z0-9]_PASS|[A-Z0-9]_PASSWD)\#(owner)\s*(?:(?:\#(isVerb))\s*)?[:：]\#(valueStart)(?=\#(valueCharacter)*[0-9!@#%^&*+])\#(valueCharacter){6,}"#,
        #"\#(secretName())\s*(?:(?:\#(isVerb))\s*)?[:：]\#(valueStart)[A-Za-z]{6,}["'”」』`]?\s*(?:$|[.,;，。、；)）])"#,
        // admin, pass: abc123
        #"\b(?i:pass)\s*[:：=]\#(valueStart)(?=[!-~]*[0-9])(?=[!-~]*[A-Za-z])\#(valueCharacter){6,}"#,
        // 密码是 abc123、密码改成了 abc123、账号密码是 admin / abc123、the password for the admin panel is abc123
        #"\#(secretName())\#(owner)(?:\#(isVerb)|\#(changedVerb))\#(valueStart)(?:\#(account)(?!\#(harmlessValue)))?(?=\#(valueCharacter)*[0-9])\#(valueCharacter){4,}"#,
        // 密码 abc123、密码abc123。Kubernetes secret db-v2 这样的是名字，所以单独一个 secret 不算
        #"(?:\#(secretName(allowing: "client[_ -]?secret"))\s+|(?:密码|密碼|口令|密钥|密鑰|金鑰|私钥|私鑰|令牌|パスワード|パスフレーズ|トークン))\#(valueStart)(?=[!-~]*[0-9])(?=[!-~]*[A-Za-z])[A-Za-z0-9!@#%^&*+_-]{6,}(?:\s|$|["'”」』`.,;?，。、；！？(（)）])"#,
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

    /// 用来认出重复的事实：不看大小写、多余的空白和句末的标点。
    /// 中间的标点要看：`app_db_1` 和 `app-db-1`、`/app` 和 `~/app` 是两回事。
    static func normalized(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .,;!。，；！"))
    }
}
