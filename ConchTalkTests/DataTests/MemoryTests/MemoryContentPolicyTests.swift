/// 文件说明：MemoryContentPolicyTests，验证哪些内容不能写进长期记忆。
import Testing
@testable import ConchTalk

@Suite("MemoryContentPolicy")
struct MemoryContentPolicyTests {
    @Test("各种写法的密码和密钥都能认出来", arguments: [
        "数据库密码：hunter2xyz", "数据库密码是 hunter2xyz", "root 密码 hunter2xyz", "口令:Abc@12345", "密碼：hunter2xyz", "パスワードは hunter2xyz です", "パスワード：hunter2xyz",
        "The password is hunter2xyz", "password: hunter2xyz", "Password hunter2xyz", "passphrase: correcthorse", "DB_PASSWORD=supersecret psql",
        "export STRIPE_KEY=abcdef123456", "token = abcdefgh", #"{"api_key": "abcdef123"}"#, "mysql://root:secret@db.internal:3306/app",
        "Authorization: Bearer abcdef.ghijkl", "OPENAI key sk-abcdefghijklmnop", "ghp_abcdefghijklmnop", "github_pat_abcdefghij12",
        "glpat-abcdefghijkl", "AKIAABCDEFGHIJKLMNOP", "-----BEGIN OPENSSH PRIVATE KEY-----", "jwt eyJhbGciOiJI.eyJzdWIiOiIx",
        "The password for the admin panel is Hunter22x", "The password is: Hunter22x", "The password was changed to Hunter22x",
        "Grafana login: admin, pass: Hunter22x", "DB_PASS: Hunter22x", "MinIO secret key: Zx81kd93kdQ2", "The Stripe key is sk_live_51Habcdefghijkl",
        "数据库密码是：Hunter22x", "数据库密码改成了 Hunter22x", "数据库密码设为 Hunter22x", "数据库密码Hunter22x", "账号密码是 admin / Hunter22x", "資料庫密碼是：Hunter22x",
        "API 密鑰是 3f8a9c21d7", "パスワードは：Hunter22x", "パスワードは『Hunter22x』", "パスワードを Hunter22x に変更した", "APIキーは 3f8a9c21d7", "记住：后台密码是：Hunter22x",
        "Remember: the password for the admin panel is Hunter22x", "数据库密码是 20261201abc", "The password is 7200abcd", "数据库密码是 123456",
        "password: 8812xyz!", "数据库密码是 7200sunny!", "The password is 2026-12abc", "password: disabled99x", "Root password: 30days!x", "密码是 1password",
        "数据库密码是 888888，每月更换", "客户端 client secret 8f3a9c21d7b4", "Bitwarden 主密码改为了 Kestrel-7741-blue", "记住：订单数据库的账号是 orders，密码是 Kestrel-7741-blue。",
        "パスフレーズは kestrel7741blue です", "暗証番号は 482913", "アクセスキー：AKx9f3kd02", "シークレットキーは 9f3kd02xx1", "私钥口令是 Kestrel7741",
        "MySQL 的 root 密码已重置为 Abc12345", "root 密码已改为 Abc12345", "数据库密码修改为 Abc12345", "密码现在是 Abc12345", "密码（root）：Abc12345",
        "用户名和密码分别是 admin 和 Abc12345", "用户 admin，密码 Abc12345；端口 5432", "用户 admin，密码 Abc12345（只读）", "The root password is now Hunter22x",
        "Password for root: Hunter22x", "The password for 10.0.0.5 is Hunter22x", "The username and password are admin and Hunter22x", "パスワードは現在 Hunter22x です",
        "APP_KEY=base64:3f8a9c21d7e6b5a43f8a9c21d7e6b5a4=", "oc login --token=sha256~Zx81kQ9w2Lm4Tt0", "密码是 x123456", "root 密码是 hs1234", "password: x1234567",
        "OpenAIのキーはsk-abcdefghijklmnopqrst", "OpenAI 的 key 是sk-abcdefghijklmnopqrst", "GitHub 用ghp_abcdefghijklmnop1234拉代码", "AWS の AKIAABCDEFGHIJKLMNOPを使う",
        "redis://:Hunter22x@10.0.0.5:6379/0",
    ])
    func recognizesSecrets(text: String) {
        #expect(MemoryContentPolicy.containsSecret(text))
    }

    @Test("说明密钥放在哪里、是哪一种、什么时候改的句子可以记", arguments: [
        "数据库密码保存在 /etc/app/secret.env", "密码：已经改成只能用密钥登录", "密码：/etc/app/secret.env", "密码是每 90 天换一次", "The password is required for sudo",
        "Token: stored in /etc/foo", "token is valid for 3600 seconds", "API key: $OPENAI_API_KEY", "The deploy key is at ~/.ssh/deploy_ed25519",
        "パスワード認証は無効", "Password login is disabled, use keys on port 2222", "Nginx listens on 8443 and proxies to http://127.0.0.1:3017",
        "用户要求只能在晚上 11 点以后重启", "主键是 user_id", "git remote is git@github.com:acme/app.git", "Release 2026.12.3 (sha 4f1c2d3e4f1c2d3e4f1c2d3e) is live",
        "Backups use the private key id_ed25519 in /root/.ssh", "部署用的密钥 id_ed25519_deploy 放在 /root/.ssh 下面",
        "Backups use the private key id_rsa in /root/.ssh", "Deploys use the key /root/.ssh/id_ed25519", "SSH 使用密钥 id_ed25519 登录，禁用密码登录",
        "部署用的密钥是 id_ed25519", "Deploys use the private key id_ed25519", "数据库密码是2026年12月改的", "数据库密码是 2026-12-01 改的", "パスワードは1Passwordに保存している",
        "パスワードは2026年12月に変更済み", "Root password: disabled", "The refresh token is 7200 seconds old", "token 是 7200 秒过期",
        "Kubernetes secret db-credentials-v2", "PARTITION_KEY=tenant_id", "The password for the admin panel is rotated every 90 days",
        "The password for sudo is in /etc/app1/secret", "The password of the orders database was changed on 2026-12-01", "数据库密码改成了每 90 天轮换",
        "nginx 的 proxy_pass 指向 backend_v2", "All smoke tests pass: 128/128 on node18", "访问令牌通过 OAuth2 获取", "パスワードを 90 日ごとに変更する",
        "订单服务的访问令牌在 1Password 里", "The API token for Grafana is stored in vault at secret/grafana2",
        "SSH password login was changed to key-only on 2026-12-01", "The password for the replica was set to expire after 90days",
        "API key for Stripe is in /srv/app/.env.2", "登录密钥改成了 ed25519", "SSH 密钥是 rsa4096", "The password is 12-character random and rotated monthly",
        "パスワードは32文字以上", "密码长度至少 12 位", "The root password was changed on 2026-12-01", "Password is the same as on web01", "用户要求密码每 90 天更换一次",
        "Nginx 用 proxy_pass http://127.0.0.1:3017 转发", "订单网关监听 3017 端口，配置在 /tmp/ct/gateway.conf", "token 的有效期是 3600 秒",
        "JWT token 有效期是 3600 秒，用 RS256 签名", "The secret key is base64 encoded in /srv/app/.env",
        "The private key is PKCS8 and lives in /etc/ssl/private", "API key is stored in AWS SSM under /prod/api2/key",
        "パスワードは Vault の secret/db2 にある", "The app reads its token from APP_TOKEN2", "Backups go to s3://acme-backup2/db every night at 02:30",
        "订单服务的单元是 orders-api.service，程序在 /srv/orders/bin/api，监听 3017 端口", "PostgreSQL 16 在 10.0.0.9:5432，库名 orders_v2，账号 orders",
        "証明書は 2027-03-01 に期限切れ、certbot が毎日更新", "用户只允许用密钥登录，端口 2222", "The user wants password logins to stay disabled on port 22",
        "记住：登录 web01 用的私钥是 aws-tokyo-1.pem", "SSH 私钥：aws-tokyo-1.pem", "The private key is aws-tokyo-1.pem in ~/.ssh", "备份用的加密密钥是 AES-256-GCM",
        "The API uses Bearer authentication", "The API uses Bearer authentication.", "Grafana 在 http://10.0.0.5:3000，管理员邮箱是admin@example.com",
        "Grafanaは http://10.0.0.5:3000、通知先はops@example.com", "Use the password for sudo. The app port is 8443 on web1", "The token (JWT) is valid for 3600 seconds",
        "密码修改为每 90 天一次", "root 密码已改为只能在控制台使用", "The password for web01.example.com is in 1Password", "密码现在是 32 位", "密码和端口分别是必填项",
        "The password is random and 32 characters long", "The root password is now only known to the user", "数据库密码和端口都在 /etc/app/db.env2",
    ])
    func keepsHarmlessFacts(text: String) {
        #expect(!MemoryContentPolicy.containsSecret(text))
    }

    @Test("大小写、空白和句末标点不同的算重复")
    func normalizes() {
        #expect(MemoryContentPolicy.normalized("Nginx  在 8443 端口。") == MemoryContentPolicy.normalized("nginx 在 8443 端口"))
    }

    @Test("数字、路径或名字里的符号不同，就不是同一件事", arguments: [
        ("端口 3017", "端口 3020"), ("The database is app_db_1", "The database is app-db-1"), ("Data is in /data", "Data is in ~/data"),
        ("Deploy with make deploy", "Deploy with make -deploy"), ("version is 1.12", "version is 11.2"), ("cron runs * 2 * * *", "cron runs 2 * * * *"),
    ])
    func keepsDifferentFactsApart(first: String, second: String) {
        #expect(MemoryContentPolicy.normalized(first) != MemoryContentPolicy.normalized(second))
    }
}
