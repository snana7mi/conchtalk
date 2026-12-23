/// 文件说明：MemoryContentPolicyTests，验证哪些内容不能写进长期记忆。
import Testing
@testable import ConchTalk

@Suite("MemoryContentPolicy")
struct MemoryContentPolicyTests {
    @Test("各种写法的密码和密钥都能认出来", arguments: [
        "数据库密码：hunter2xyz", "数据库密码是 hunter2xyz", "root 密码 hunter2xyz", "口令:Abc@12345", "密碼：hunter2xyz",
        "パスワードは hunter2xyz です", "パスワード：hunter2xyz",
        "The password is hunter2xyz", "password: hunter2xyz", "Password hunter2xyz", "passphrase: correcthorse",
        "DB_PASSWORD=supersecret psql", "export STRIPE_KEY=abcdef123456", "token = abcdefgh", #"{"api_key": "abcdef123"}"#,
        "mysql://root:secret@db.internal:3306/app", "Authorization: Bearer abcdef.ghijkl",
        "OPENAI key sk-abcdefghijklmnop", "ghp_abcdefghijklmnop", "github_pat_abcdefghij12", "glpat-abcdefghijkl", "AKIAABCDEFGHIJKLMNOP",
        "-----BEGIN OPENSSH PRIVATE KEY-----", "jwt eyJhbGciOiJI.eyJzdWIiOiIx",
    ])
    func recognizesSecrets(text: String) {
        #expect(MemoryContentPolicy.containsSecret(text))
    }

    @Test("说明密钥放在哪里、怎么用的句子可以记", arguments: [
        "数据库密码保存在 /etc/app/secret.env", "密码：已经改成只能用密钥登录", "密码：/etc/app/secret.env", "密码是每 90 天换一次",
        "The password is required for sudo", "Token: stored in /etc/foo", "token is valid for 3600 seconds", "API key: $OPENAI_API_KEY",
        "The deploy key is at ~/.ssh/deploy_ed25519", "パスワード認証は無効", "Password login is disabled, use keys on port 2222",
        "Nginx listens on 8443 and proxies to http://127.0.0.1:3017", "用户要求只能在晚上 11 点以后重启", "主键是 user_id",
        "git remote is git@github.com:acme/app.git", "Release 2026.12.3 (sha 4f1c2d3e4f1c2d3e4f1c2d3e) is live",
    ])
    func keepsHarmlessFacts(text: String) {
        #expect(!MemoryContentPolicy.containsSecret(text))
    }

    @Test("比较时忽略大小写和标点，不忽略数字")
    func normalizes() {
        #expect(MemoryContentPolicy.normalized("Nginx 在 8443 端口。") == MemoryContentPolicy.normalized("nginx 在 8443 端口"))
        #expect(MemoryContentPolicy.normalized("端口 3017") != MemoryContentPolicy.normalized("端口 3020"))
    }
}
