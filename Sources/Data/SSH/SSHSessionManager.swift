/// 文件说明：SSHSessionManager，负责多服务器 SSH 客户端实例的生命周期管理与路由。
import Foundation

// MARK: - LastConnectionParams

/// 记录上一次成功连接的参数，用于断线重连。
private struct LastConnectionParams {
    let server: Server
    let password: String?
    let keychainService: KeychainServiceProtocol
}

// MARK: - SSHSessionManager

/// SSHSessionManager：
/// 维护「服务器 ID -> SSH 客户端」映射，统一处理连接建立、断开与重连。
/// 支持 OS 自动探测与断线自动重连。
/// `@MainActor` 保证 AsyncMutex 内部状态由 MainActor 串行保护。
@Observable
@MainActor
final class SSHSessionManager {
    private let knownHostsStore: KnownHostsStore
    private let hostKeyPrompter: (any HostKeyPrompting)?
    private var clients: [UUID: NIOSSHClient] = [:]

    init(knownHostsStore: KnownHostsStore = KnownHostsStore(), hostKeyPrompter: (any HostKeyPrompting)? = nil) {
        self.knownHostsStore = knownHostsStore
        self.hostKeyPrompter = hostKeyPrompter
    }

    /// 每个服务器检测到的远端操作系统名称。
    private var detectedOS: [UUID: String] = [:]

    /// 每个服务器探测到的工具能力。
    private var detectedCapabilities: [UUID: ServerCapabilities] = [:]

    /// 每个服务器的 ~/AGENTS.md 与 ~/.agents/skills 摘要缓存（按连接生命周期，断开时清除）。
    private var agentInstructionsCache: [UUID: ServerAgentInstructions] = [:]

    /// 当前已建立 SSH 连接的服务器 ID 集合，供 UI 观察（如对话列表的绿色发光效果）。
    var activeConnectionIDs: Set<UUID> = []

    /// 每个服务器的连接建立时间。
    private var connectionStartTimes_: [UUID: Date] = [:]

    /// 上一次成功连接的参数缓存，用于自动重连。
    private var lastConnectionParams: [UUID: LastConnectionParams] = [:]

    /// SwiftData 存储（由 DependencyContainer 注入），用于持久化系统环境探测结果。
    var store: SwiftDataStore?

    /// per-server 锁，connect/disconnect 共享同一把锁。
    private var serverLocks: [UUID: AsyncMutex] = [:]

    /// 重连退避策略。
    private let reconnectPolicy = SSHReconnectPolicy()
    /// 每服务器重连进度（attempt, maxAttempts），供 UI 观察。
    private(set) var reconnectProgress: [UUID: (attempt: Int, maxAttempts: Int)] = [:]
    /// 每服务器正在进行的自动重连，同一时间只有一个。
    private var reconnectTasks: [UUID: Task<Bool, Never>] = [:]

    /// 断线后等待自动重连最多多久（秒）。
    nonisolated private static let reconnectWait: TimeInterval = 30
    /// 工具的时限要在命令自己的时限之外留出这么多：打开通道没有回应（15 秒）、等重连、再打开一次通道、收尾。
    nonisolated static let reconnectAllowance: TimeInterval = 15 + reconnectWait + 15 + 15

    /// SSH exec channel 的 shell 初始化前缀。
    /// non-login non-interactive shell 不会自动加载用户配置，导致 nvm、~/.local/bin 等
    /// 路径不在 PATH 中。在探测脚本和 ACP 启动命令前 source 常见配置文件来补全 PATH。
    nonisolated static let shellInitPrefix = """
    for f in ~/.bashrc ~/.profile ~/.bash_profile; do [ -f "$f" ] && . "$f" 2>/dev/null; done; \
    export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"; [ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh" 2>/dev/null; \

    """

    /// 获取或创建指定服务器的 per-server 锁。
    private func lockForServer(_ serverID: UUID) -> AsyncMutex {
        if let lock = serverLocks[serverID] { return lock }
        let lock = AsyncMutex()
        serverLocks[serverID] = lock
        return lock
    }

    // MARK: - 连接管理

    /// 确保到指定服务器的 SSH 连接已建立（快速路径 + 加锁 + double-check）。
    /// - Parameters:
    ///   - server: 目标服务器配置。
    ///   - password: 密码认证凭据（密码登录时使用）。
    ///   - keychainService: 用于读取私钥与口令的安全存储服务。
    ///   - canConfirmHostKey: 能否弹出主机密钥确认。后台任务传 `false`，遇到未信任的密钥直接失败。
    /// - Throws: 凭据缺失、凭据读取失败或底层连接失败时抛出。
    func ensureConnected(
        to server: Server,
        password: String?,
        keychainService: KeychainServiceProtocol,
        canConfirmHostKey: Bool = true
    ) async throws {
        // 快速路径
        if let client = clients[server.id], await client.isConnected {
            activeConnectionIDs.insert(server.id)
            return
        }

        let lock = lockForServer(server.id)
        try await lock.lock()
        defer { lock.unlock() }

        // double-check
        if let client = clients[server.id], await client.isConnected {
            activeConnectionIDs.insert(server.id)
            return
        }

        // 清理旧连接
        if clients[server.id] != nil {
            await performDisconnect(from: server.id)
        }

        try await connect(
            to: server,
            password: password,
            keychainService: keychainService,
            canConfirmHostKey: canConfirmHostKey
        )
    }

    /// 为指定服务器建立 SSH 连接并登记运行时状态。
    /// - Parameters:
    ///   - server: 目标服务器配置。
    ///   - password: 密码认证凭据（密码登录时使用）。
    ///   - keychainService: 用于读取私钥与口令的安全存储服务。
    ///   - canConfirmHostKey: 能否弹出主机密钥确认，见 `ensureConnected`。
    /// - Throws: 凭据缺失、凭据读取失败或底层连接失败时抛出。
    func connect(
        to server: Server,
        password: String?,
        keychainService: KeychainServiceProtocol,
        canConfirmHostKey: Bool = true
    ) async throws {
        var sshKeyData: Data? = nil
        var keyPassphrase: String? = nil

        if case .privateKey(let keyID) = server.authMethod {
            sshKeyData = try keychainService.getSSHKey(withID: keyID)
            guard sshKeyData != nil else {
                throw SSHError.authenticationFailed
            }
            keyPassphrase = try keychainService.getKeyPassphrase(forKeyID: keyID)
        }

        let client = NIOSSHClient(
            knownHostsStore: knownHostsStore,
            hostKeyPrompter: canConfirmHostKey ? hostKeyPrompter : nil
        )
        await client.setServerID(server.id)
        await client.setOnDisconnected { [weak self] serverID in
            Task { @MainActor [weak self] in
                self?.handleUnexpectedDisconnection(serverID: serverID)
            }
        }
        try await client.connect(to: server, password: password, sshKeyData: sshKeyData, keyPassphrase: keyPassphrase)
        clients[server.id] = client
        activeConnectionIDs.insert(server.id)
        connectionStartTimes_[server.id] = Date()

        // 缓存连接参数以供重连使用
        lastConnectionParams[server.id] = LastConnectionParams(
            server: server,
            password: password,
            keychainService: keychainService
        )

        // 快速探测 OS 与包管理器（同步，<200ms），立即可用
        await detectQuickProfile(for: server.id, client: client)

        // ACP 代理探测放后台异步执行，不阻塞连接返回
        Task { @MainActor [weak self] in
            await self?.detectAgentsInBackground(for: server.id, client: client)
        }
    }

    /// 获取已连接服务器的名称映射（用于 Live Activity 等场景）。
    func connectedServerNames() -> [UUID: String] {
        var result: [UUID: String] = [:]
        for id in activeConnectionIDs {
            if let params = lastConnectionParams[id] {
                result[id] = params.server.name
            }
        }
        return result
    }

    /// 获取已连接服务器的连接建立时间。
    func connectionStartTimes() -> [UUID: Date] {
        var result: [UUID: Date] = [:]
        for id in activeConnectionIDs {
            if let time = connectionStartTimes_[id] {
                result[id] = time
            }
        }
        return result
    }

    /// 公开 API：加锁后断连。锁获取失败 → 直接返回，不做无锁清理。
    /// 主动断开后不再自动重连，正在进行的退避重连也一并停止。
    func disconnect(from serverID: UUID) async {
        clearReconnectState(for: serverID)
        let lock = lockForServer(serverID)
        do {
            try await lock.lock()
        } catch {
            // poisoned/cancelled → 不执行无锁清理（避免与 ensureConnected 交错）。
            return
        }
        defer { lock.unlock() }
        await performDisconnect(from: serverID)
    }

    /// 内部：实际断连逻辑（不加锁，由调用方持锁）。
    private func performDisconnect(from serverID: UUID) async {
        if let client = clients[serverID] {
            await client.disconnect()
            clients.removeValue(forKey: serverID)
        }
        activeConnectionIDs.remove(serverID)
        connectionStartTimes_.removeValue(forKey: serverID)
        lastConnectionParams.removeValue(forKey: serverID)
        detectedOS.removeValue(forKey: serverID)
        detectedCapabilities.removeValue(forKey: serverID)
        agentInstructionsCache.removeValue(forKey: serverID)
    }

    /// 断开全部 SSH 连接 — 逐服务器走 disconnect(from:)（内部加锁）。
    func disconnectAll() async {
        let serverIDs = Array(clients.keys)
        for serverID in serverIDs {
            await disconnect(from: serverID)
        }
        // 注意：不做 serverLocks.removeAll()。
        // 若有 in-flight 的 ensureConnected 还在等锁，清空字典会降低串行保证。
        // 锁实例是轻量对象，保留无性能影响。App 退出时自然回收。
    }

    /// 获取指定服务器对应的客户端实例。
    func getClient(for serverID: UUID) -> NIOSSHClient? {
        return clients[serverID]
    }

    /// 取当前可用的连接。刚断开或正在自动重连时先等它恢复。
    /// - Throws: 没有连接、重连失败或等待超时时抛出 `SSHError.notConnected`。
    func liveClient(for serverID: UUID, waitingUpTo limit: Duration = .seconds(reconnectWait)) async throws -> NIOSSHClient {
        let start = ContinuousClock.now
        while true {
            if let client = clients[serverID], await client.isConnected { return client }
            // 断线通知是异步的，重连可能还没登记，先等一小会儿再下结论
            let waited = start.duration(to: .now)
            guard waited < (reconnectTasks[serverID] != nil ? limit : .seconds(1)) else {
                throw SSHError.notConnected
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// 是否有连接，或正在自动重连。
    func hasClientOrIsReconnecting(for serverID: UUID) -> Bool {
        clients[serverID] != nil || reconnectTasks[serverID] != nil
    }

    /// 检查指定服务器是否有活跃的 SSH 连接。
    func isConnected(serverID: UUID) async -> Bool {
        guard let client = clients[serverID] else { return false }
        return await client.isConnected
    }

    /// 主动探测所有已断开的服务器 ID（发送轻量命令验证连接存活，无清理副作用）。
    func findDisconnectedServers() async -> [UUID] {
        let snapshot = clients
        return await withTaskGroup(of: UUID?.self, returning: [UUID].self) { group in
            for (serverID, client) in snapshot {
                group.addTask {
                    // 不能只读 isConnected flag —— 后台挂起期间 keep-alive 冻结，flag 不会更新。
                    // 必须主动发命令探测连接是否真正存活。
                    let alive: Bool
                    do {
                        _ = try await client.execute(command: "echo __probe__", timeout: 5)
                        alive = true
                    } catch {
                        alive = false
                    }
                    return alive ? nil : serverID
                }
            }

            var deadIDs: [UUID] = []
            for await disconnectedID in group {
                if let disconnectedID {
                    deadIDs.append(disconnectedID)
                }
            }
            return deadIDs
        }
    }

    // MARK: - OS 查询

    /// 获取指定服务器检测到的操作系统名称。
    func getDetectedOS(for serverID: UUID) -> String {
        return detectedOS[serverID] ?? "Linux"
    }

    // MARK: - 服务器 AGENTS.md / Skills

    /// 只读读取服务器账号下的 ~/AGENTS.md 与 ~/.agents/skills 摘要；每个连接只读取一次。
    /// 读取失败（超时、断线）不缓存，下次任务再试；非 POSIX 服务器缓存为空结果。
    func agentInstructions(for serverID: UUID) async -> ServerAgentInstructions? {
        if let cached = agentInstructionsCache[serverID] {
            return cached.isEmpty ? nil : cached
        }
        guard let client = clients[serverID] else { return nil }
        do {
            let output = try await client.execute(command: ServerAgentInstructions.probeCommand, timeout: 5)
            let parsed = ServerAgentInstructions.parse(output)
                ?? ServerAgentInstructions(agentsMarkdown: nil, skills: [])
            // 读取期间连接可能已断开或重连，仅在同一客户端仍在时写入缓存。
            if clients[serverID] === client {
                agentInstructionsCache[serverID] = parsed
            }
            return parsed.isEmpty ? nil : parsed
        } catch {
            print("[AgentInstructions] Failed to read server instructions for server=\(serverID): \(error)")
            return nil
        }
    }

    // MARK: - 能力探测

    /// 快速探测 OS 与包管理器（同步执行，<200ms），连接时立即调用。
    private func detectQuickProfile(for serverID: UUID, client: NIOSSHClient) async {
        guard let store else { return }

        // OS 信息
        var osInfo = "unknown"
        do {
            let detailed = try await client.execute(
                command: "uname -a 2>/dev/null; cat /etc/os-release 2>/dev/null || sw_vers 2>/dev/null || true"
            )
            let trimmed = detailed.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                osInfo = trimmed
                let shortOS = trimmed.components(separatedBy: " ").first ?? "unknown"
                if !shortOS.isEmpty {
                    detectedOS[serverID] = shortOS
                }
            }
        } catch {
            // 探测失败时 osInfo 保持 "unknown"
        }

        // 包管理器
        let packageManager = await PackageManagerDetector.detect(
            using: { command in try await client.execute(command: command) }
        )

        // 先保存不含工具列表的 profile（后台探测完成后会追加）
        let profile = SystemProfile(
            serverID: serverID,
            detectedAt: Date(),
            osInfo: osInfo,
            packageManager: packageManager,
            installedTools: []
        )

        do {
            try await store.upsertSystemProfile(profile)
        } catch {
            print("[SystemProfile] Failed to save quick profile for server=\(serverID): \(error)")
        }
    }

    /// 后台探测 ACP 代理安装状态，完成后更新 profile 与运行时能力。
    private func detectAgentsInBackground(for serverID: UUID, client: NIOSSHClient) async {
        guard let store else { return }

        let agentNames = SystemProfile.agentToolNames
        var tools: [SystemProfile.ToolInfo] = []

        do {
            // SSH exec channel 是 non-login non-interactive shell，需 source 用户配置补全 PATH
            let output = try await client.execute(command: Self.shellInitPrefix + Self.agentCheckScript(for: agentNames))
            tools = Self.parseAgentCheck(output)
        } catch {
            // 探测失败时 tools 为空
        }

        // 补齐未出现的 agent 为不可用
        let detectedNames = Set(tools.map(\.name))
        for name in agentNames where !detectedNames.contains(name) {
            tools.append(SystemProfile.ToolInfo(name: name, available: false, version: nil, path: nil))
        }

        // 合并到已有 profile（保留 OS 和包管理器信息）
        if let existing = try? await store.fetchSystemProfile(forServer: serverID) {
            let updated = SystemProfile(
                serverID: serverID,
                detectedAt: Date(),
                osInfo: existing.osInfo,
                packageManager: existing.packageManager,
                installedTools: tools
            )
            try? await store.upsertSystemProfile(updated)
            let caps = updated.toCapabilities()
            detectedCapabilities[serverID] = caps
            await client.setCapabilities(caps)
        }
    }

    /// 在服务器上查找代理的脚本，每个名字输出一行 `TOOL:名字:路径:版本`。
    /// 只说 ACP 的程序不认 `--version`，会直接启动并等待输入，所以不给它们输入。
    nonisolated static func agentCheckScript(for names: [String]) -> String {
        names.map { name in
            """
            if command -v \(name) >/dev/null 2>&1; then \
            ver=$(\(name) --version </dev/null 2>&1 | head -1); \
            echo "TOOL:\(name):$(command -v \(name)):$ver"; \
            else echo "TOOL:\(name):NOT_FOUND:"; fi
            """
        }.joined(separator: "; ")
    }

    /// 解析 `agentCheckScript` 的输出。
    nonisolated static func parseAgentCheck(_ output: String) -> [SystemProfile.ToolInfo] {
        output.components(separatedBy: "\n").compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("TOOL:") else { return nil }
            let parts = trimmed.dropFirst(5).components(separatedBy: ":")
            guard parts.count >= 2 else { return nil }
            guard parts[1] != "NOT_FOUND" else {
                return SystemProfile.ToolInfo(name: parts[0], available: false, version: nil, path: nil)
            }
            let version = parts[2...].joined(separator: ":").trimmingCharacters(in: .whitespacesAndNewlines)
            return SystemProfile.ToolInfo(
                name: parts[0],
                available: true,
                // 不认 `--version` 的程序输出的是报错，不是版本
                version: version.contains(/\d+\.\d+/) ? version : nil,
                path: parts[1]
            )
        }
    }

    /// 从 SwiftData 获取指定服务器的系统环境探测结果。
    func fetchSystemProfile(for serverID: UUID) async -> SystemProfile? {
        guard let store else { return nil }
        return try? await store.fetchSystemProfile(forServer: serverID)
    }

    /// 重新探测并更新系统环境信息（对话结束后有写操作时调用）。
    /// 只刷新 ACP 代理状态，通用工具不再探测。
    func refreshSystemProfile(for serverID: UUID) async {
        guard let client = clients[serverID] else { return }
        await detectAgentsInBackground(for: serverID, client: client)
    }

    /// 获取指定服务器探测到的能力。
    func getCapabilities(for serverID: UUID) -> ServerCapabilities {
        detectedCapabilities[serverID] ?? .unknown
    }

    /// 重新探测指定服务器的能力（如安装适配器后刷新）。
    func refreshCapabilities(for serverID: UUID) async {
        guard let client = clients[serverID] else { return }
        await detectAgentsInBackground(for: serverID, client: client)
    }

    // MARK: - 意外断线处理

    /// 连接意外断开时立即更新 UI 状态（移除绿色光晕），并在后台退避重连。
    /// 清理由后续的 health check（ChatView 内）或 findDisconnectedServers（前台恢复）负责。
    private func handleUnexpectedDisconnection(serverID: UUID) {
        activeConnectionIDs.remove(serverID)

        // 密码登录的服务器必须带上密码，否则每次重连都会认证失败
        if let params = lastConnectionParams[serverID] {
            Task { [weak self] in
                await self?.reconnectWithBackoff(
                    server: params.server,
                    password: params.password,
                    keychainService: params.keychainService
                )
            }
        }
    }

    // MARK: - 自动重连

    /// 检查指定服务器连接是否存活，若已断开则尝试自动重连。
    /// 加锁保证与 ensureConnected / disconnect 互斥，避免并发创建多个客户端实例。
    func checkAndReconnect(server: Server, password: String? = nil, keychainService: KeychainServiceProtocol? = nil) async {
        let serverID = server.id

        if let client = clients[serverID], await client.isConnected {
            activeConnectionIDs.insert(serverID)
            return
        }

        guard let params = reconnectParams(server: server, password: password, keychainService: keychainService) else { return }
        // 失败后保持断开即可
        try? await reconnectOnce(with: params)
    }

    /// 重连用的参数：优先用传入的，没有传凭据服务时用上一次连接的。
    private func reconnectParams(server: Server, password: String?, keychainService: KeychainServiceProtocol?) -> LastConnectionParams? {
        keychainService.map { LastConnectionParams(server: server, password: password, keychainService: $0) }
            ?? lastConnectionParams[server.id]
    }

    // MARK: - 退避重连

    /// 带指数退避的自动重连。已经有一个在进行时，等它的结果。
    /// - Returns: 是否成功重连。
    @discardableResult
    func reconnectWithBackoff(server: Server, password: String? = nil, keychainService: KeychainServiceProtocol? = nil) async -> Bool {
        let serverID = server.id
        if let running = reconnectTasks[serverID] { return await running.value }

        guard let params = reconnectParams(server: server, password: password, keychainService: keychainService) else { return false }

        let task = Task { await runReconnectAttempts(with: params) }
        reconnectTasks[serverID] = task
        let succeeded = await task.value
        // 等待期间可能已经被停止，又开始了新的一次，那就不能动它的状态
        if reconnectTasks[serverID] == task { clearReconnectState(for: serverID) }
        return succeeded
    }

    /// 逐次尝试，任务被取消时停下。每次尝试单独获取锁，等待期间不持有。
    private func runReconnectAttempts(with params: LastConnectionParams) async -> Bool {
        let serverID = params.server.id
        for attempt in 0..<reconnectPolicy.maxAttempts {
            guard !Task.isCancelled else { return false }
            reconnectProgress[serverID] = (attempt: attempt + 1, maxAttempts: reconnectPolicy.maxAttempts)
            do {
                try await reconnectOnce(with: params)
                return true
            } catch let error as SSHError where error.unconfirmedHostKey != nil {
                // 主机密钥变了，再试也一样，要等用户自己连接时确认
                return false
            } catch {
                guard attempt < reconnectPolicy.maxAttempts - 1 else { break }
                try? await Task.sleep(for: .seconds(reconnectPolicy.delay(forAttempt: attempt)))
            }
        }
        return false
    }

    /// 重新连接一次。连接已经恢复时什么都不做。
    private func reconnectOnce(with params: LastConnectionParams) async throws {
        let serverID = params.server.id
        let lock = lockForServer(serverID)
        try await lock.lock()
        defer { lock.unlock() }
        try Task.checkCancellation()

        // 拿到锁之后，连接可能已经被其他路径恢复
        if let client = clients[serverID], await client.isConnected {
            activeConnectionIDs.insert(serverID)
            return
        }
        await performDisconnect(from: serverID)
        // 自动重连时用户不一定在看，确认窗口也可能弹不出来；一直等的话，这台服务器的其他操作都会卡住
        try await connect(
            to: params.server,
            password: params.password,
            keychainService: params.keychainService,
            canConfirmHostKey: false
        )
    }

    /// 停止指定服务器正在进行的自动重连（用于手动断开或删除服务器）。
    func clearReconnectState(for serverID: UUID) {
        reconnectTasks.removeValue(forKey: serverID)?.cancel()
        reconnectProgress[serverID] = nil
    }

    // MARK: - 目录探测

    /// 列出远端目录下的子目录名（用于目录浏览器）。
    func listDirectory(path: String, serverID: UUID) async throws -> [String] {
        guard let client = getClient(for: serverID) else { return [] }
        let escapedPath = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let rawOutput = try await client.execute(
            command: "ls -1 -p \(escapedPath) 2>/dev/null | grep '/$' | sed 's/\\/$//' | head -50"
        )
        return rawOutput.strippingANSIEscapes()
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// 解析远端用户主目录路径。
    func resolveHomeDirectory(serverID: UUID) async throws -> String {
        guard let client = getClient(for: serverID) else { return "/" }
        let rawOutput = try await client.execute(command: "echo $HOME")
        let home = rawOutput.strippingANSIEscapes().trimmingCharacters(in: .whitespacesAndNewlines)
        return home.isEmpty ? "/" : home
    }
}

#if DEBUG
extension SSHSessionManager {
    /// 测试注入：向会话管理器注册一个客户端，避免测试依赖真实网络连接。
    /// 仅用于单元测试构造可控场景。
    func registerClientForTesting(serverID: UUID, client: NIOSSHClient) {
        clients[serverID] = client
    }

    /// 测试辅助：手动设置重连进度。
    func setReconnectProgressForTesting(serverID: UUID, attempt: Int, maxAttempts: Int) {
        reconnectProgress[serverID] = (attempt: attempt, maxAttempts: maxAttempts)
    }
}
#endif
