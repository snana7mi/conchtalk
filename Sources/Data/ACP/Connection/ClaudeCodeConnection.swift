/// 文件说明：ClaudeCodeConnection，Claude Code CLI 的原生传输连接。

import Foundation
@preconcurrency import ACPModel
@preconcurrency import Citadel

// MARK: - 消息翻译器

/// ClaudeCodeMessageTranslator：将 Claude Code 原生消息翻译为 ACPModel SessionUpdate。
/// 纯函数集合，不持有状态，便于单元测试。
nonisolated enum ClaudeCodeMessageTranslator {

    /// 将 assistant 消息的单个 content block 翻译为 SessionUpdate。
    static func translateContentBlock(_ block: ClaudeContentBlock) -> SessionUpdate {
        switch block {
        case .text(let text):
            return .agentMessageChunk(.text(TextContent(text: text)))
        case .thinking(let text):
            return .agentThoughtChunk(.text(TextContent(text: text)))
        case .toolUse(_, "TodoWrite", let input):
            return .plan(todoPlan(input))
        case .toolUse(let id, let name, let input):
            return .toolCall(ToolCallUpdate(
                toolCallId: id,
                status: .inProgress,
                title: input["description"]?.stringValue ?? name,
                kind: toolKind(for: name),
                rawInput: AnyCodable(AnyCodableJSON.object(input).plainValue),
                _meta: [AgentToolStep.toolNameKey: AnyCodable(name)]
            ))
        }
    }

    /// Claude Code 用 TodoWrite 工具维护计划，按计划清单显示。
    private static func todoPlan(_ input: [String: AnyCodableJSON]) -> Plan {
        guard case .array(let todos) = input["todos"] else { return Plan(entries: []) }
        return Plan(entries: todos.compactMap { todo in
            guard case .object(let fields) = todo, let content = fields["content"]?.stringValue else { return nil }
            let status = fields["status"]?.stringValue.flatMap(PlanEntryStatus.init(rawValue:)) ?? .pending
            return PlanEntry(content: content, priority: .medium, status: status)
        })
    }

    /// 将 user 消息中的 tool_result 翻译为 SessionUpdate。
    static func translateToolResult(_ result: ClaudeToolResultContent) -> SessionUpdate {
        .toolCallUpdate(ToolCallUpdateDetails(
            toolCallId: result.toolUseId ?? "unknown",
            status: result.isError ? .failed : .completed,
            content: result.content.map { [.content(.text(TextContent(text: $0)))] }
        ))
    }

    /// 从 control_request 构造权限请求描述文本。
    static func permissionDescription(from request: ClaudeControlRequest) -> String {
        if let title = request.request.title {
            return title
        }
        let toolName = request.request.toolName ?? "unknown"
        let inputStr = request.request.input?
            .map { "\($0.key): \($0.value.stringValue ?? String(describing: $0.value))" }
            .joined(separator: ", ") ?? ""
        return "\(toolName)(\(inputStr))"
    }

    /// 根据 Claude Code 工具名推断 ACP ToolKind。
    private static func toolKind(for toolName: String) -> ToolKind {
        switch toolName {
        case "Bash": return .execute
        case "Read", "Glob", "Grep": return .read
        case "Edit", "Write": return .edit
        case "WebFetch", "WebSearch": return .fetch
        default: return .execute
        }
    }
}

// MARK: - 启动命令

/// ClaudeCodeCommandBuilder：构造远端 Claude Code CLI 启动命令（纯函数，便于单元测试）。
nonisolated enum ClaudeCodeCommandBuilder {
    /// --permission-prompt-tool stdio：需要授权的工具调用以 control_request(can_use_tool) 经 stdout 发给本端，
    /// 由 App 权限 UI 决定后回写 control_response（与官方 Agent SDK 的 canUseTool 机制相同）。
    /// - Parameter resumeSessionId: 非空且通过安全校验时追加 `--resume <id>`，在原会话上继续（CLI 默认沿用原 session ID）。
    static func launchCommand(cwd: String, resumeSessionId: String? = nil) -> String {
        let escapedCwd = cwd.replacingOccurrences(of: "'", with: "'\\''")
        var resumeFlag = ""
        if let resumeSessionId, AgentSessionIdValidator.isSafe(resumeSessionId) {
            resumeFlag = " --resume \(resumeSessionId)"
        }
        return "sh -c 'cd \"\(escapedCwd)\" && exec claude -p\(resumeFlag) --output-format stream-json --input-format stream-json --verbose --permission-prompt-tool stdio'"
    }
}

// MARK: - ClaudeCodeConnection

/// ClaudeCodeConnection：通过 SSH 直接与 Claude Code CLI 通信。
///
/// 架构：持久进程模式。启动一个 `claude -p --input-format stream-json --output-format stream-json` 进程，
/// 通过 stdin 持续发送 JSON prompt，stdout 接收 NDJSON 流式输出。
/// 关键：启动后必须立即发送第一条 JSON 消息到 stdin，否则 Claude Code 会因为 stdin 无数据而退出。
actor ClaudeCodeConnection: AgentConnection {
    private let sshClient: SSHClient
    private var transport: SSHProcessTransport?
    private var routerTask: Task<Void, Never>?
    private var sessionId: String = ""
    private let promptCompletionSignal = BufferedCompletionSignal()
    private let canceledTurnDrainSignal = BufferedCompletionSignal()
    private var isDrainingCanceledTurn = false
    private var canceledTurnDrainTask: Task<Void, Never>?

    private var updateHandler: (@Sendable (SessionUpdate) async -> Void)?
    private var disconnectHandler: (@Sendable () async -> Void)?

    /// 权限请求回调：由 DirectAgentSession 设置，桥接到 UI 审批流程。
    var permissionRequestHandler: (@Sendable (ACPPermissionRequest) async -> Bool)?

    /// 可用的 slash commands（从 system.init 提取）。
    private(set) var availableCommands: [AvailableCommand] = []
    private(set) var modelsInfo: ModelsInfo?
    private(set) var modesInfo: ModesInfo?
    private(set) var configOptions: [SessionConfigOption] = []

    init(sshClient: SSHClient) {
        self.sshClient = sshClient
    }

    func setUpdateHandler(_ handler: @escaping @Sendable (SessionUpdate) async -> Void) {
        updateHandler = handler
    }

    func setDisconnectHandler(_ handler: @escaping @Sendable () async -> Void) {
        disconnectHandler = handler
    }

    func setConfigUpdateHandler(_ handler: @escaping @Sendable () async -> Void) {}

    func setPermissionHandler(_ handler: @escaping @Sendable (ACPPermissionRequest) async -> Bool) {
        permissionRequestHandler = handler
    }

    // MARK: - AgentConnection

    var agentSessionId: String? { sessionId.isEmpty ? nil : sessionId }

    func connect(cwd: String) async throws -> AgentConnectionInfo {
        try await connect(cwd: cwd, resumeSessionId: nil)
    }

    /// 带 `--resume` 启动；会话不存在等原因导致 CLI 启动失败时，自动退回新会话。
    func connect(cwd: String, resumeSessionId: String?) async throws -> AgentConnectionInfo {
        guard let resumeSessionId, AgentSessionIdValidator.isSafe(resumeSessionId) else {
            return try await launch(cwd: cwd, resumeSessionId: nil)
        }
        do {
            return try await launch(cwd: cwd, resumeSessionId: resumeSessionId)
        } catch {
            print("[ClaudeCodeConnection] Resume \(resumeSessionId) failed: \(error); starting a new session")
            await disconnect()
            return try await launch(cwd: cwd, resumeSessionId: nil)
        }
    }

    private func launch(cwd: String, resumeSessionId: String?) async throws -> AgentConnectionInfo {
        print("[ClaudeCodeConnection] connect() called, cwd=\(cwd), resume=\(resumeSessionId ?? "-")")

        // 启动持久 Claude Code 进程
        let command = ClaudeCodeCommandBuilder.launchCommand(cwd: cwd, resumeSessionId: resumeSessionId)
        let proc = SSHProcessTransport(sshClient: sshClient, command: command)
        try await proc.start()
        self.transport = proc

        // 正常模式：完整 init 握手

        // 关键：立即发送初始化 prompt 到 stdin，否则 Claude Code 会因 stdin 无数据退出。
        // /cost 不消耗 token，仅触发 init 流程。
        let initPrompt = ClaudeCodeUserMessage(text: "/cost")
        let initData = try JSONEncoder().encode(initPrompt)
        guard let initJson = String(data: initData, encoding: .utf8) else {
            throw ACPTransportError.encodingFailed
        }
        try await proc.writeLine(initJson)
        print("[ClaudeCodeConnection] Sent initial /cost prompt to stdin")

        // 等待 system.init 消息
        var iterator = proc.lines.makeAsyncIterator()
        let initMessage = try await waitForSystemInit(iterator: &iterator)
        self.sessionId = initMessage.sessionId

        // 等待初始 /cost 的 result 消息
        try await waitForResult(iterator: &iterator)
        print("[ClaudeCodeConnection] Init complete, session=\(sessionId)")

        // 启动持久消息路由
        startMessageRouter(iterator: iterator)

        // 构建 models 和 commands
        let modelsInfo = Self.buildModelsInfo(from: initMessage)
        let commands = Self.buildAvailableCommands(from: initMessage)
        self.modelsInfo = modelsInfo
        self.availableCommands = commands

        let version = initMessage.claudeCodeVersion ?? ""
        let displayName = version.isEmpty ? "Claude Code" : "Claude Code \(version)"

        return AgentConnectionInfo(
            displayName: displayName,
            models: modelsInfo,
            modes: nil,
            configOptions: [],
            availableCommands: commands,
            resumed: resumeSessionId != nil
        )
    }

    func sendPrompt(_ text: String) async throws -> StopReason {
        guard let transport else {
            throw ACPConnectionError.notConnected
        }
        if isDrainingCanceledTurn {
            try await canceledTurnDrainSignal.wait()
        }
        let turnToken = await promptCompletionSignal.beginTurn()

        // 通过 stdin 发送 JSON prompt 到持久进程
        let msg = ClaudeCodeUserMessage(text: text, sessionId: sessionId)
        let data = try JSONEncoder().encode(msg)
        guard let json = String(data: data, encoding: .utf8) else {
            throw ACPTransportError.encodingFailed
        }
        try await transport.writeLine(json)

        // 等待 result 消息（允许 result 早于 wait 注册到达）。
        try await promptCompletionSignal.wait(for: turnToken)
        return .endTurn
    }

    func cancelPrompt() async {
        let turnToken = await promptCompletionSignal.activeTurnToken()
        guard turnToken > 0 else { return }
        isDrainingCanceledTurn = true
        await promptCompletionSignal.fail(CancellationError(), for: turnToken)
        canceledTurnDrainTask?.cancel()
        canceledTurnDrainTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            await self?.finishCanceledTurnDrainIfNeeded()
        }
        // 官方中断方式：发送 control_request(subtype=interrupt)，CLI 结束当前轮并输出 result。
        // 旧实现写入 Ctrl-C 字节：exec 通道下只是 NDJSON stdin 上的噪声，PTY 回退时则变成 SIGINT 杀掉整个进程。
        let interrupt = ClaudeCodeControlRequestMessage.interrupt(requestId: Self.makeControlRequestId())
        if let data = try? JSONEncoder().encode(interrupt),
           let json = String(data: data, encoding: .utf8) {
            try? await transport?.writeLine(json)
        }
    }

    /// 生成客户端 control_request 的唯一 ID（官方 SDK 用 req_<序号>_<随机 hex>，CLI 只要求唯一）。
    private static func makeControlRequestId() -> String {
        "req_conchtalk_\(UUID().uuidString.prefix(8).lowercased())"
    }

    func disconnect() async {
        routerTask?.cancel()
        routerTask = nil
        await transport?.close()
        transport = nil
        let turnToken = await promptCompletionSignal.activeTurnToken()
        if turnToken > 0 {
            await promptCompletionSignal.fail(ACPConnectionError.disconnected, for: turnToken)
        }
    }

    /// 进程 stderr / 非 JSON 噪声的诊断摘要后缀，拼到连接失败错误里方便定位
    /// （否则只报 "exited without ..."，看不到 claude 真正的报错原因，如鉴权失败）。
    private var diagnosticSuffix: String {
        let summary = transport?.diagnosticLog.summary ?? ""
        return summary.isEmpty ? "" : " Diagnostics: \(summary)"
    }

    // MARK: - Init 阶段（顺序消费迭代器）

    /// 等待 system.init 消息（跳过 hook_started / hook_response 等非 init system 消息）。
    private func waitForSystemInit(
        iterator: inout AsyncThrowingStream<String, Error>.AsyncIterator
    ) async throws -> ClaudeSystemInit {
        let decoder = JSONDecoder()
        while let line = try await iterator.next() {
            guard line.hasPrefix("{"), let data = line.data(using: .utf8) else { continue }
            do {
                let msg = try decoder.decode(ClaudeCodeMessage.self, from: data)
                if case .system(let initMsg) = msg, initMsg.isInit {
                    print("[ClaudeCodeConnection] system.init received, session=\(initMsg.sessionId)")
                    return initMsg
                }
            } catch {
                print("[ClaudeCodeConnection] waitForInit decode error: \(error)")
            }
        }
        throw ACPConnectionError.protocolError("Claude Code exited without sending system.init.\(diagnosticSuffix)")
    }

    /// 等待 result 消息（初始化阶段用，消费同一个迭代器）。
    private func waitForResult(
        iterator: inout AsyncThrowingStream<String, Error>.AsyncIterator
    ) async throws {
        let decoder = JSONDecoder()
        while let line = try await iterator.next() {
            guard line.hasPrefix("{"), let data = line.data(using: .utf8) else { continue }
            if let msg = try? decoder.decode(ClaudeCodeMessage.self, from: data),
               case .result = msg {
                return
            }
        }
        throw ACPConnectionError.protocolError("Claude Code exited without sending result.\(diagnosticSuffix)")
    }

    // MARK: - 持久消息路由

    /// 启动持久消息路由（从迭代器持续消费消息，直到进程退出）。
    private func startMessageRouter(iterator: AsyncThrowingStream<String, Error>.AsyncIterator) {
        var iter = iterator
        let decoder = JSONDecoder()

        routerTask = Task { [weak self] in
            do {
                while let line = try await iter.next() {
                    guard let self else { return }
                    guard line.hasPrefix("{"), let data = line.data(using: .utf8) else { continue }
                    guard let msg = try? decoder.decode(ClaudeCodeMessage.self, from: data) else { continue }
                    await self.handleMessage(msg)
                }
                await self?.handleUnexpectedExit()
            } catch {
                await self?.handleUnexpectedExit()
            }
        }
    }

    /// 处理单条消息。
    private func handleMessage(_ msg: ClaudeCodeMessage) async {
        switch msg {
        case .system:
            break  // init 已在 connect() 中处理

        case .assistant(let assistantMsg):
            for block in assistantMsg.message.content {
                let update = ClaudeCodeMessageTranslator.translateContentBlock(block)
                await updateHandler?(update)
            }

        case .user(let userMsg):
            if let content = userMsg.message?.content {
                for item in content where item.type == "tool_result" {
                    let update = ClaudeCodeMessageTranslator.translateToolResult(item)
                    await updateHandler?(update)
                }
            }

        case .result:
            await resolveResult()

        case .controlRequest(let req):
            await handlePermissionRequest(req)

        case .keepAlive:
            break
        }
    }

    private func resolveResult() async {
        if isDrainingCanceledTurn {
            isDrainingCanceledTurn = false
            canceledTurnDrainTask?.cancel()
            canceledTurnDrainTask = nil
            await canceledTurnDrainSignal.succeed()
            return
        }
        let turnToken = await promptCompletionSignal.activeTurnToken()
        guard turnToken > 0 else { return }
        await promptCompletionSignal.succeed(for: turnToken)
    }

    // MARK: - 权限处理

    private func handlePermissionRequest(_ req: ClaudeControlRequest) async {
        // 只有 can_use_tool 走权限 UI；其他子类型（hook_callback、mcp_message 等）本端未注册，回复 error。
        if let subtype = req.request.subtype, subtype != "can_use_tool" {
            await writeControlResponse(.error(
                requestId: req.requestId,
                message: "Unsupported control request subtype: \(subtype)"
            ))
            return
        }

        let description = ClaudeCodeMessageTranslator.permissionDescription(from: req)

        let update = SessionUpdate.toolCall(ToolCallUpdate(
            toolCallId: req.requestId,
            status: .pending,
            title: description,
            kind: .execute
        ))
        await updateHandler?(update)

        let permRequest = ACPPermissionRequest(
            description: description,
            tool: req.request.toolName,
            options: []  // Claude Code 是 allow/deny 二选协议，无 ACP options
        )
        let approved = await permissionRequestHandler?(permRequest) ?? false

        let response: ClaudeCodeControlResponse
        if approved {
            response = ClaudeCodeControlResponse.allow(requestId: req.requestId, input: req.request.input)
        } else {
            response = ClaudeCodeControlResponse.deny(requestId: req.requestId, message: "User denied")
        }
        await writeControlResponse(response)
    }

    private func writeControlResponse(_ response: ClaudeCodeControlResponse) async {
        if let data = try? JSONEncoder().encode(response),
           let json = String(data: data, encoding: .utf8) {
            try? await transport?.writeLine(json)
        }
    }

    private func handleUnexpectedExit() async {
        if isDrainingCanceledTurn {
            isDrainingCanceledTurn = false
            canceledTurnDrainTask?.cancel()
            canceledTurnDrainTask = nil
            await canceledTurnDrainSignal.fail(ACPConnectionError.disconnected)
        }
        let turnToken = await promptCompletionSignal.activeTurnToken()
        if turnToken > 0 {
            await promptCompletionSignal.fail(ACPConnectionError.disconnected, for: turnToken)
        }
        await disconnectHandler?()
    }

    private func finishCanceledTurnDrainIfNeeded() async {
        guard isDrainingCanceledTurn else { return }
        isDrainingCanceledTurn = false
        canceledTurnDrainTask = nil
        await canceledTurnDrainSignal.succeed()
    }

    // MARK: - Models / Commands 构建

    /// 从 system.init 构建 ModelsInfo。
    private static func buildModelsInfo(from initMsg: ClaudeSystemInit) -> ModelsInfo? {
        guard let currentModel = initMsg.model else { return nil }

        let knownModels: [(id: String, name: String)] = [
            ("claude-opus-4-6", "Claude Opus 4.6"),
            ("claude-sonnet-4-6", "Claude Sonnet 4.6"),
            ("claude-haiku-4-5", "Claude Haiku 4.5"),
        ]

        let baseModelId = currentModel.replacingOccurrences(
            of: "\\[.*\\]$", with: "", options: .regularExpression
        )

        var models = knownModels.map { ModelInfo(modelId: $0.id, name: $0.name, description: nil) }
        if !models.contains(where: { $0.modelId == baseModelId }) {
            models.insert(ModelInfo(modelId: baseModelId, name: currentModel, description: nil), at: 0)
        }

        return ModelsInfo(currentModelId: baseModelId, availableModels: models)
    }

    /// 从 system.init 的 slash_commands 构建 AvailableCommand 列表。
    private static func buildAvailableCommands(from initMsg: ClaudeSystemInit) -> [AvailableCommand] {
        guard let commands = initMsg.slashCommands else { return [] }
        return commands.map { AvailableCommand(name: $0, description: "/\($0)") }
    }
}
