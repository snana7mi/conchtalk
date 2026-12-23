/// 文件说明：ACPClientConnection，管理与远端 ACP 代理的连接、会话和消息路由。

import Foundation
@preconcurrency import ACPModel

/// SessionNewRequestPayload：
/// `session/new` 的请求参数。为兼容新版 ACP CLI，显式携带 `mcpServers`。
nonisolated struct SessionNewRequestPayload: Encodable, Sendable {
    /// 会话工作目录（必须为绝对路径）。
    let cwd: String
    /// 兼容字段：显式声明 MCP server 列表；默认空数组表示不注入额外 MCP。
    let mcpServers: [String]

    init(cwd: String, mcpServers: [String] = []) {
        self.cwd = cwd
        self.mcpServers = mcpServers
    }
}

/// SessionRestoreRequestPayload：
/// `session/resume` 与 `session/load` 的请求参数（ACP 稳定规范：sessionId + cwd + mcpServers）。
nonisolated struct SessionRestoreRequestPayload: Encodable, Sendable {
    let sessionId: String
    let cwd: String
    let mcpServers: [String]

    init(sessionId: String, cwd: String, mcpServers: [String] = []) {
        self.sessionId = sessionId
        self.cwd = cwd
        self.mcpServers = mcpServers
    }
}

/// SessionReply：
/// 代理对新建、恢复会话和修改选项的回复，以及选项变化的通知里的内容。
/// 协议要求忽略认不出类型的选项，所以逐个解码，不让一个新选项作废整个回复。
private nonisolated struct SessionReply: Decodable {
    var sessionId: SessionId?
    var modes: ModesInfo?
    var models: ModelsInfo?
    var configOptions: [SessionConfigOption]?

    private enum CodingKeys: CodingKey {
        case sessionId, modes, models, configOptions
    }

    private struct Option: Decodable {
        let known: SessionConfigOption?

        init(from decoder: any Decoder) throws {
            known = try? SessionConfigOption(from: decoder)
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try? container.decode(SessionId.self, forKey: .sessionId)
        modes = try? container.decode(ModesInfo.self, forKey: .modes)
        models = try? container.decode(ModelsInfo.self, forKey: .models)
        configOptions = try? container.decode([Option].self, forKey: .configOptions).compactMap(\.known)
    }

    /// 恢复会话时代理可以什么都不回答。
    init(_ result: AnyCodable?) {
        guard let data = try? JSONEncoder().encode(result),
              let reply = try? JSONDecoder().decode(Self.self, from: data) else { return }
        self = reply
    }

    func session(_ id: SessionId) -> NewSessionResponse {
        NewSessionResponse(sessionId: id, modes: modes, models: models, configOptions: configOptions)
    }
}

/// ACPSessionRestoreMethod：恢复既有会话时选用的 ACP 方法。
nonisolated enum ACPSessionRestoreMethod: Equatable, Sendable {
    /// `session/resume`：不回放历史（需 `sessionCapabilities.resume`）。
    case resume
    /// `session/load`：代理会先以 session/update 回放全部历史（需 `loadSession: true`）。
    case load

    /// 按代理能力选择恢复方式：优先 resume（无回放），其次 load；都不支持返回 nil。
    static func preferred(for capabilities: AgentCapabilities?) -> ACPSessionRestoreMethod? {
        if capabilities?.sessionCapabilities?.resume != nil { return .resume }
        if capabilities?.loadSession == true { return .load }
        return nil
    }
}

/// ACPClientConnection：管理与远端 ACP 代理的完整生命周期。
/// 负责初始化握手、Session 管理、请求/响应 ID 匹配、通知分发。
actor ACPClientConnection {
    private let transport: ACPTransport
    private let requestTimeoutSeconds: TimeInterval

    /// RequestTimeoutPolicy：请求超时策略。
    private enum RequestTimeoutPolicy {
        /// 固定超时：从发出请求计时（initialize / session/new / set_config 等短请求）。
        case fixed(TimeInterval)
        /// 空闲超时：收到任意入站消息即续期（session/prompt 长 turn）。
        case idle(TimeInterval)
    }

    /// prompt 专用空闲超时（秒）：连续无任何入站消息超过该时长判定挂死。
    /// 正常 turn 中代理至少有流式 update / 工具请求进来，不会触发。
    private let promptIdleTimeoutSeconds: TimeInterval

    /// 最近一次入站消息时间（response / notification / request 任意消息都刷新）。
    private var lastInboundActivity: ContinuousClock.Instant = .now

    private var nextRequestId: Int = 1
    private var pendingRequests: [String: CheckedContinuation<AnyCodable?, Error>] = [:]
    private var messageRouterTask: Task<Void, Never>?

    private(set) var agentInfo: ACPModel.AgentInfo?
    private(set) var agentCapabilities: AgentCapabilities?
    /// 代理提供的登录方式。
    private(set) var authMethods: [AuthMethod] = []

    /// session/load 回放期间丢弃 session/update：历史已在本地聊天记录中，重复渲染会造成消息翻倍。
    private var suppressSessionUpdates = false

    /// 会话更新回调：代理发送流式更新时调用。处理完一条才读下一条消息。
    var sessionUpdateHandler: (@Sendable (SessionUpdate) async -> Void)?

    /// 权限请求回调：代理请求用户审批时调用。
    var permissionRequestHandler: (@Sendable (ACPPermissionRequest) async -> Bool)?

    func setUpdateHandler(_ handler: @escaping @Sendable (SessionUpdate) async -> Void) {
        sessionUpdateHandler = handler
    }

    func setPermissionHandler(_ handler: @escaping @Sendable (ACPPermissionRequest) async -> Bool) {
        permissionRequestHandler = handler
    }

    init(
        transport: ACPTransport,
        requestTimeoutSeconds: TimeInterval = 120,
        promptIdleTimeoutSeconds: TimeInterval = 300
    ) {
        self.transport = transport
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.promptIdleTimeoutSeconds = promptIdleTimeoutSeconds
    }

    // MARK: - 生命周期

    /// 本端支持的协议版本。
    private static let protocolVersion = 1

    /// 连接到代理并完成初始化握手。
    func connect() async throws -> InitializeResponse {
        try await transport.start()
        startMessageRouter()

        let params = InitializeRequest(
            protocolVersion: Self.protocolVersion,
            // 只声明真正实现的能力：本端未实现 fs/read_text_file、fs/write_text_file、terminal/*
            // （handleAgentRequest 对它们回 -32601），按 ACP 规范应声明为 false，代理会改用自身工具。
            clientCapabilities: ClientCapabilities(
                fs: FileSystemCapabilities(readTextFile: false, writeTextFile: false),
                terminal: false,
                // 声明以后，代理才会给出开关类的选项
                session: ClientSessionCapabilities(
                    configOptions: SessionConfigOptionsCapabilities(boolean: BooleanConfigOptionCapabilities())
                )
            ),
            clientInfo: ClientInfo(name: "ConchTalk", version: AppVersion.shortVersion)
        )

        guard let resultValue = try await sendRequest(method: "initialize", params: params) else {
            throw ACPConnectionError.protocolError("Initialize returned nil result")
        }

        // 代理不支持我们的版本时，会回答它自己的版本。新版本的回复格式不同，所以先看版本再解码
        if let version = (resultValue.value as? [String: any Sendable])?["protocolVersion"] as? Int,
           version > Self.protocolVersion {
            throw ACPConnectionError.unsupportedVersion(version)
        }

        let data = try JSONEncoder().encode(resultValue)
        let result = try JSONDecoder().decode(InitializeResponse.self, from: data)

        agentInfo = result.agentInfo
        agentCapabilities = result.agentCapabilities
        authMethods = result.authMethods ?? []
        return result
    }

    /// 用代理提供的一种方式登录。只用于不需要用户操作的方式，`headless` 告诉代理不要打开浏览器。
    func authenticate(methodId: String) async throws {
        let params = AuthenticateRequest(methodId: methodId, _meta: ["headless": AnyCodable(true)])
        _ = try await sendRequest(method: "authenticate", params: params)
    }

    /// 断开连接，清理所有资源。
    func disconnect() async {
        messageRouterTask?.cancel()
        messageRouterTask = nil

        for (_, continuation) in pendingRequests {
            continuation.resume(throwing: ACPConnectionError.disconnected)
        }
        pendingRequests.removeAll()

        await transport.close()
    }

    // MARK: - Session 操作

    /// 创建新会话。
    /// cwd 必须是已解析的绝对路径（`~` 和 `$HOME` 不会被远端 shell 展开）。
    func createSession(cwd: String) async throws -> NewSessionResponse {
        let params = SessionNewRequestPayload(cwd: cwd)
        let reply = SessionReply(try await sendRequest(method: "session/new", params: params))
        guard let sessionId = reply.sessionId else {
            throw ACPConnectionError.protocolError("session/new returned no session ID")
        }
        return reply.session(sessionId)
    }

    /// 恢复既有会话（`session/resume`，不回放历史）。
    func resumeSession(sessionId: String, cwd: String) async throws -> NewSessionResponse {
        let params = SessionRestoreRequestPayload(sessionId: sessionId, cwd: cwd)
        let reply = SessionReply(try await sendRequest(method: "session/resume", params: params))
        return reply.session(SessionId(sessionId))
    }

    /// 加载既有会话（`session/load`）。代理在响应前回放的历史 update 全部丢弃。
    func loadSession(sessionId: String, cwd: String) async throws -> NewSessionResponse {
        suppressSessionUpdates = true
        defer { suppressSessionUpdates = false }
        let params = SessionRestoreRequestPayload(sessionId: sessionId, cwd: cwd)
        let reply = SessionReply(try await sendRequest(method: "session/load", params: params))
        // 协议里这个回复没有会话 ID，有的旧代理会带上
        return reply.session(reply.sessionId ?? SessionId(sessionId))
    }

    /// 发送 prompt 并等待完成。返回这一轮为什么结束。
    func prompt(sessionId: SessionId, text: String) async throws -> StopReason {
        let params = SessionPromptRequest(
            sessionId: sessionId,
            prompt: [.text(TextContent(text: text))]
        )
        guard let resultValue = try await sendRequest(
            method: "session/prompt",
            params: params,
            timeoutPolicy: .idle(promptIdleTimeoutSeconds)
        ) else {
            throw ACPConnectionError.protocolError("session/prompt returned nil result")
        }
        // 以后可能多出别的原因。认不出也说明这一轮已经结束，不能当成出错
        let reason = (resultValue.value as? [String: any Sendable])?["stopReason"] as? String
        return reason.flatMap(StopReason.init(rawValue:)) ?? .endTurn
    }

    /// 取消当前 prompt 执行。
    func cancelPrompt(sessionId: SessionId) async throws {
        let params = CancelSessionRequest(sessionId: sessionId)
        let paramsValue = try encodeToAnyCodable(params)
        let notification = ACPMessage.notification(JSONRPCNotification(
            method: "session/cancel",
            params: paramsValue
        ))
        try await transport.send(notification)
    }

    // MARK: - Config

    /// 设置 session config option（走 session/set_config_option RPC）。
    /// 改一个选项可能影响别的选项，所以代理会回答全部选项的新状态。
    func setConfigOption(
        sessionId: SessionId, configId: SessionConfigId, value: SessionConfigOptionValue
    ) async throws -> [SessionConfigOption]? {
        let params = SetSessionConfigOptionRequest(
            sessionId: sessionId,
            configId: configId,
            value: value
        )
        return SessionReply(try await sendRequest(method: "session/set_config_option", params: params)).configOptions
    }

    /// 切换 model（走 session/set_model RPC）。
    func setModel(sessionId: SessionId, modelId: String) async throws {
        let params = SetModelRequest(sessionId: sessionId, modelId: modelId)
        _ = try await sendRequest(method: "session/set_model", params: params)
    }

    /// 切换 mode（走 session/set_mode RPC）。
    func setMode(sessionId: SessionId, modeId: String) async throws {
        let params = SetModeRequest(sessionId: sessionId, modeId: modeId)
        _ = try await sendRequest(method: "session/set_mode", params: params)
    }

    // MARK: - 内部

    /// 启动消息路由后台 Task。
    private func startMessageRouter() {
        let transport = self.transport
        messageRouterTask = Task { [weak self] in
            guard self != nil else { return }
            do {
                for try await message in transport.messages {
                    await self?.routeMessage(message)
                }
                // 消息流正常结束 — 代理进程退出或 SSH 通道关闭
                print("[ACPClientConnection] Message stream ended (agent exited)")
                await self?.handleTransportClosed()
            } catch {
                print("[ACPClientConnection] Message router error: \(error)")
                await self?.handleTransportError(error)
            }
        }
    }

    /// 路由单条消息到对应处理器。
    private func routeMessage(_ message: ACPMessage) async {
        lastInboundActivity = .now
        #if DEBUG
        switch message {
        case .response(let resp):
            print("[ACP:Router] Response id=\(resp.id), hasError=\(resp.error != nil)")
        case .notification(let notif):
            print("[ACP:Router] Notification method=\(notif.method)")
        case .request(let req):
            print("[ACP:Router] Request id=\(req.id) method=\(req.method)")
        }
        #endif

        switch message {
        case .response(let response):
            let key = response.id.description
            guard let continuation = pendingRequests.removeValue(forKey: key) else {
                print("[ACPClientConnection] No pending request for response id: \(key)")
                return
            }
            if let error = response.error {
                // 包含 error.data 以提供更详细的诊断信息
                let data = error.data.flatMap { try? String(data: JSONEncoder().encode($0), encoding: .utf8) }
                continuation.resume(throwing: ACPConnectionError.agentError(
                    code: error.code, message: error.message, data: data
                ))
            } else {
                continuation.resume(returning: response.result)
            }

        case .notification(let notification):
            await handleNotification(method: notification.method, params: notification.params)

        case .request(let request):
            handleAgentRequest(id: request.id, method: request.method, params: request.params)
        }
    }

    /// 处理代理发来的通知。
    private func handleNotification(method: String, params: AnyCodable?) async {
        guard method == "session/update", let params else { return }
        do {
            let data = try JSONEncoder().encode(params)
            // 优先尝试 ACPModel 标准解码
            do {
                let notification = try JSONDecoder().decode(SessionUpdateNotification.self, from: data)
                await deliver(notification.update)
                return
            } catch {
                #if DEBUG
                print("[ACPClientConnection] Standard decode failed: \(error)")
                #endif
            }
            // Fallback：处理非标准 update 类型（thinking_chunk, text_chunk, turn_complete, end_turn 等）
            // 以及标准类型但 ContentBlock 解码失败的情况（如未知 content type）
            if let fallbackUpdate = Self.decodeFallbackUpdate(from: data) {
                await deliver(fallbackUpdate)
            } else {
                #if DEBUG
                let preview = String(data: data, encoding: .utf8)?.prefix(300) ?? "nil"
                print("[ACPClientConnection] Failed to decode session/update, raw: \(preview)")
                #endif
            }
        } catch {
            print("[ACPClientConnection] Failed to encode session/update params: \(error)")
        }
    }

    /// 分发 update；session/load 回放期间丢弃历史内容类 update，但保留命令 / 配置 / 模式等状态类 update。
    private func deliver(_ update: SessionUpdate) async {
        if suppressSessionUpdates && Self.isReplayedContent(update) { return }
        await sessionUpdateHandler?(update)
    }

    /// 是否为会话内容类 update（session/load 回放的历史消息、思考、工具调用、计划）。
    nonisolated static func isReplayedContent(_ update: SessionUpdate) -> Bool {
        switch update {
        case .configOptionUpdate, .availableCommandsUpdate, .currentModeUpdate, .usageUpdate:
            return false
        default:
            return true
        }
    }

    /// Fallback 解码：处理 ACPModel SessionUpdate 不支持的非标准 update 类型，
    /// 以及标准类型因 ContentBlock 解码失败而需要降级处理的情况。
    private static func decodeFallbackUpdate(from data: Data) -> SessionUpdate? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let updateDict = json["update"] as? [String: Any],
              let updateType = updateDict["sessionUpdate"] as? String else {
            return nil
        }

        // 从 update dict 直接提取文本（非标准格式）
        let directText = updateDict["text"] as? String ?? ""
        // 从 content block 提取文本（标准格式，ContentBlock 类型未知时手动解析）
        let contentText: String = {
            guard let content = updateDict["content"] as? [String: Any] else { return "" }
            return content["text"] as? String ?? ""
        }()
        let text = directText.isEmpty ? contentText : directText

        switch updateType {
        // 非标准类型（部分代理的扩展格式）
        case "thinking_chunk", "thinking":
            return .agentThoughtChunk(.text(TextContent(text: text)))
        case "text_chunk", "text":
            return .agentMessageChunk(.text(TextContent(text: text)))
        case "turn_complete", "end_turn":
            // prompt() 返回来表示完成，这里静默忽略
            return nil
        case "tool_result":
            let name = (updateDict["toolCall"] as? [String: Any])?["name"] as? String ?? "tool"
            let result = (updateDict["toolCall"] as? [String: Any])?["result"] as? String ?? ""
            return .toolCallUpdate(ToolCallUpdateDetails(
                toolCallId: name,
                status: .completed,
                content: result.isEmpty ? nil : [.content(.text(TextContent(text: result)))]
            ))
        // 标准类型（ContentBlock 解码失败时的降级路径）
        case "agent_message_chunk":
            guard !text.isEmpty else { return nil }
            return .agentMessageChunk(.text(TextContent(text: text)))
        case "agent_thought_chunk":
            guard !text.isEmpty else { return nil }
            return .agentThoughtChunk(.text(TextContent(text: text)))
        case "config_option_update":
            // 其中有认不出类型的选项
            struct Notification: Decodable { let update: SessionReply }
            let options = (try? JSONDecoder().decode(Notification.self, from: data))?.update.configOptions
            return options.map { .configOptionUpdate($0) }
        // 已知可忽略的标准类型
        case "usage_update", "session_info_update",
             "available_commands_update", "current_mode_update":
            return nil
        default:
            print("[ACPClientConnection] Unknown update type: \(updateType)")
            return nil
        }
    }

    /// 处理代理发来的请求（如权限请求）。
    private func handleAgentRequest(id: ACPModel.RequestId, method: String, params: AnyCodable?) {
        Task {
            switch method {
            case "session/request_permission":
                await handlePermissionRequest(id: id, params: params)
            default:
                let errorResponse = ACPMessage.response(JSONRPCResponse(
                    id: id,
                    result: nil,
                    error: JSONRPCError(code: -32601, message: "Method not found: \(method)", data: nil)
                ))
                try? await transport.send(errorResponse)
            }
        }
    }

    /// 处理 session/request_permission：规范解码优先，失败回退旧自定义结构
    /// （与 decodeFallbackUpdate 的兼容风格一致）。
    private func handlePermissionRequest(id: ACPModel.RequestId, params: AnyCodable?) async {
        guard let params, let data = try? JSONEncoder().encode(params) else {
            await respondPermission(id: id, outcome: PermissionOutcome(cancelled: true))
            return
        }

        // 1. 规范解码优先（ACP 规范参数：{sessionId, toolCall, options}）
        if let request = try? JSONDecoder().decode(RequestPermissionRequest.self, from: data) {
            let bridged = ACPPermissionRequest(
                description: request.toolCall.title ?? request.toolCall.toolCallId,
                tool: request.toolCall.kind?.rawValue,
                options: request.options.map {
                    AgentPermissionOption(optionId: $0.optionId, name: $0.name, kind: $0.kind)
                }
            )
            guard let handler = permissionRequestHandler else {
                // 无 handler：按规范回 cancelled，而非裸 false
                await respondPermission(id: id, outcome: PermissionOutcome(cancelled: true))
                return
            }
            let approved = await handler(bridged)
            await respondPermission(
                id: id, outcome: Self.selectOutcome(approved: approved, options: request.options))
            return
        }

        // 2. 旧自定义结构 fallback（{description, tool, arguments}；响应保持旧裸布尔，兼容非标代理）
        if let legacy = try? JSONDecoder().decode(LegacyPermissionRequestPayload.self, from: data) {
            let bridged = ACPPermissionRequest(
                description: legacy.description, tool: legacy.tool, options: [])
            let approved = await permissionRequestHandler?(bridged) ?? false
            try? await sendResponse(id: id, result: AnyCodable(approved))
            return
        }

        // 3. 两种结构都解不开：统一回 cancelled
        print("[ACPClientConnection] Failed to decode permission request")
        await respondPermission(id: id, outcome: PermissionOutcome(cancelled: true))
    }

    /// 发送规范 outcome 响应。
    private func respondPermission(id: ACPModel.RequestId, outcome: PermissionOutcome) async {
        let response = RequestPermissionResponse(outcome: outcome)
        try? await sendResponse(id: id, result: try? encodeToAnyCodable(response))
    }

    /// Bool 决策 → 规范 optionId：approve 优先选 kind == allow_once，deny 优先 reject_once；
    /// 无精确匹配时取首个 allow* / reject* 前缀；options 为空回 cancelled。
    nonisolated static func selectOutcome(approved: Bool, options: [PermissionOption]) -> PermissionOutcome {
        let preferredKind = approved ? "allow_once" : "reject_once"
        let prefix = approved ? "allow" : "reject"
        if let exact = options.first(where: { $0.kind == preferredKind }) {
            return PermissionOutcome(optionId: exact.optionId)
        }
        if let prefixed = options.first(where: { $0.kind.hasPrefix(prefix) }) {
            return PermissionOutcome(optionId: prefixed.optionId)
        }
        return PermissionOutcome(cancelled: true)
    }

    /// transport 错误时取消所有等待中的请求。
    private func handleTransportError(_ error: Error) {
        for (_, continuation) in pendingRequests {
            continuation.resume(throwing: error)
        }
        pendingRequests.removeAll()
    }

    /// transport 消息流正常结束时（代理进程退出/SSH 通道关闭）的清理。
    /// 将所有 pending 请求以 disconnected 错误恢复，避免挂到超时。
    private func handleTransportClosed() {
        let pendingCount = pendingRequests.count
        if pendingCount > 0 {
            print("[ACPClientConnection] Transport closed with \(pendingCount) pending request(s)")
        }
        for (_, continuation) in pendingRequests {
            continuation.resume(throwing: ACPConnectionError.disconnected)
        }
        pendingRequests.removeAll()
    }

    /// 发送请求并等待响应，带超时（默认固定超时；session/prompt 传入空闲超时策略）。
    private func sendRequest<P: Encodable>(
        method: String,
        params: P,
        timeoutPolicy: RequestTimeoutPolicy? = nil
    ) async throws -> AnyCodable? {
        #if DEBUG
        print("[ACP:Send] method=\(method), pendingCount=\(pendingRequests.count)")
        #endif
        let id = ACPModel.RequestId.number(nextRequestId)
        nextRequestId += 1
        let key = id.description

        let paramsValue = try encodeToAnyCodable(params)
        let message = ACPMessage.request(JSONRPCRequest(id: id, method: method, params: paramsValue))
        let policy = timeoutPolicy ?? .fixed(requestTimeoutSeconds)

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AnyCodable?, Error>) in
            self.pendingRequests[key] = continuation
            self.startTimeoutGuard(key: key, policy: policy)

            Task { [weak self] in
                do {
                    try await self?.transport.send(message)
                } catch {
                    await self?.failPendingRequest(key: key, error: error)
                }
            }
        }
    }

    /// 按策略启动超时守卫。
    /// - fixed：一次性 sleep 后超时（原有行为）。
    /// - idle：轮询检查最近入站活动；发起时先刷新活动基线，避免连接静置后立即误判。
    private func startTimeoutGuard(key: String, policy: RequestTimeoutPolicy) {
        switch policy {
        case .fixed(let seconds):
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                await self?.timeoutRequest(key: key)
            }
        case .idle(let idleLimit):
            // 发出请求即视为活跃起点（请求本身是出站，但作为 idle 计时基线）
            lastInboundActivity = .now
            Task { [weak self] in
                while true {
                    try? await Task.sleep(for: .seconds(min(idleLimit, 10)))
                    guard let self else { return }
                    guard await self.isPending(key: key) else { return }  // 已 resolve，守卫退出
                    if await self.idleElapsedSeconds() >= idleLimit {
                        await self.timeoutRequest(key: key)  // 复用既有 one-shot resume
                        return
                    }
                }
            }
        }
    }

    /// 查询请求是否仍在等待响应。
    private func isPending(key: String) -> Bool {
        pendingRequests[key] != nil
    }

    /// 距最近一次入站消息的秒数。
    private func idleElapsedSeconds() -> TimeInterval {
        let elapsed = ContinuousClock.Instant.now - lastInboundActivity
        return TimeInterval(elapsed.components.seconds)
            + TimeInterval(elapsed.components.attoseconds) / 1e18
    }

    /// 超时取消指定请求。
    private func timeoutRequest(key: String) {
        if let cont = pendingRequests.removeValue(forKey: key) {
            cont.resume(throwing: ACPConnectionError.timeout)
        }
    }

    /// 发送失败时恢复对应 pending request，避免无响应悬挂。
    private func failPendingRequest(key: String, error: Error) {
        if let cont = pendingRequests.removeValue(forKey: key) {
            cont.resume(throwing: error)
        }
    }

    /// 发送响应消息。
    private func sendResponse(id: ACPModel.RequestId, result: AnyCodable?) async throws {
        let message = ACPMessage.response(JSONRPCResponse(id: id, result: result, error: nil))
        try await transport.send(message)
    }

    /// 将 Encodable 值转换为 AnyCodable。
    private func encodeToAnyCodable<T: Encodable>(_ value: T) throws -> AnyCodable {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(AnyCodable.self, from: data)
    }
}

/// AgentPermissionOption：ACP 代理提供的审批选项摘要。
nonisolated struct AgentPermissionOption: Sendable {
    let optionId: String
    let name: String
    /// allow_once / allow_always / reject_once / reject_always
    let kind: String
}

/// ACPPermissionRequest：统一的权限请求桥接类型（纯桥接，不承担 Codable 职责）。
/// ACP 路径携带代理提供的审批选项；Claude Code 路径 options 为空。
nonisolated struct ACPPermissionRequest: Sendable {
    let description: String
    let tool: String?
    let options: [AgentPermissionOption]
}

/// LegacyPermissionRequestPayload：旧自定义线格式 {description, tool, arguments} 的解码壳，
/// 仅用于兼容非标代理的 fallback 解码路径。
private nonisolated struct LegacyPermissionRequestPayload: Codable, Sendable {
    let description: String
    let tool: String?
    let arguments: AnyCodable?
}

/// ACPConnectionError：ACP 连接层错误。
nonisolated enum ACPConnectionError: LocalizedError, Sendable {
    case notConnected
    case connectionRejected(String)
    case timeout
    case protocolError(String)
    /// 代理对一个请求回答了错误。
    case agentError(code: Int, message: String, data: String?)
    /// 代理只支持更新的协议版本。
    case unsupportedVersion(Int)
    case disconnected

    /// 协议规定的「需要登录」错误码。
    static let signInRequiredCode = -32000

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "ACP transport not connected"
        case .connectionRejected(let reason):
            return "Agent rejected connection: \(reason)"
        case .timeout:
            return "ACP request timed out"
        case .protocolError(let detail):
            return "ACP protocol error: \(detail)"
        case .agentError(_, let message, let data):
            // 错误码说明不了什么，只给代理自己说的原因
            return data.map { "\(message) \($0)" } ?? message
        case .unsupportedVersion(let version):
            return String(
                localized: "This agent needs version \(version) of the agent protocol, which ConchTalk does not support yet.",
                bundle: LanguageSettings.currentBundle
            )
        case .disconnected:
            return "ACP connection lost"
        }
    }
}
