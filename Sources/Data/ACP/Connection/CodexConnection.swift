/// 文件说明：CodexConnection，Codex CLI app-server 的原生传输连接。

import Foundation
@preconcurrency import ACPModel
@preconcurrency import Citadel

// MARK: - 消息翻译器

/// CodexMessageTranslator：将 Codex 流式通知翻译为 ACPModel SessionUpdate。
/// 纯函数集合，不持有状态，便于单元测试。
nonisolated enum CodexMessageTranslator {

    /// 翻译 item/started 通知。
    static func translateItemStarted(_ item: CodexItem) -> SessionUpdate? {
        switch item.type {
        case "agentMessage":
            // commentary phase 的文本在 started 时可能有内容
            if item.phase == "commentary", let text = item.text, !text.isEmpty {
                return .agentThoughtChunk(.text(TextContent(text: text)))
            }
            // final_answer 的文本通过 delta 传递，started 只是标记开始
            return nil

        case "reasoning":
            // reasoning 的 content 通常在 completed 中，started 无需处理
            return nil

        case "commandExecution", "fileChange", "webSearch", "mcpToolCall":
            return .toolCall(ToolCallUpdate(
                toolCallId: item.id ?? "unknown",
                status: .inProgress,
                title: title(of: item),
                kind: kind(of: item),
                rawInput: rawInput(of: item),
                _meta: toolName(of: item)
            ))

        default:
            return nil
        }
    }

    /// 翻译 item/completed 通知。
    static func translateItemCompleted(_ item: CodexItem) -> SessionUpdate? {
        switch item.type {
        case "agentMessage":
            // commentary phase 的完整文本
            if item.phase == "commentary", let text = item.text, !text.isEmpty {
                return .agentThoughtChunk(.text(TextContent(text: text)))
            }
            // final_answer completed — 文本已通过 delta 发送，无需重复
            return nil

        case "commandExecution", "fileChange", "webSearch", "mcpToolCall":
            let output = item.aggregatedOutput ?? item.error?.message ?? item.result?.text ?? item.text ?? ""
            let facts: [String: any Sendable] = [
                "exit_code": item.exitCode.map { $0 as any Sendable },
                "duration_ms": item.durationMs.map { $0 as any Sendable },
            ].compactMapValues { $0 }
            return .toolCallUpdate(ToolCallUpdateDetails(
                toolCallId: item.id ?? "unknown",
                status: ["failed", "declined"].contains(item.status) ? .failed : .completed,
                kind: kind(of: item),
                title: title(of: item),
                content: output.isEmpty ? nil : [.content(.text(TextContent(text: output)))],
                rawInput: rawInput(of: item),
                rawOutput: facts.isEmpty ? nil : AnyCodable(facts),
                _meta: toolName(of: item)
            ))

        default:
            return nil
        }
    }

    // MARK: 工具调用的字段

    private static func title(of item: CodexItem) -> String? {
        switch item.type {
        case "commandExecution": item.command ?? "command"
        case "webSearch": item.query
        case "mcpToolCall": [item.server, item.tool].compactMap { $0 }.joined(separator: " / ")
        default: nil
        }
    }

    private static func kind(of item: CodexItem) -> ToolKind {
        switch item.type {
        case "commandExecution": .execute
        case "fileChange": .edit
        case "webSearch": .fetch
        default: .other
        }
    }

    private static func toolName(of item: CodexItem) -> [String: AnyCodable]? {
        switch item.type {
        case "webSearch": [AgentToolStep.toolNameKey: AnyCodable("web_search")]
        case "mcpToolCall": item.tool.map { [AgentToolStep.toolNameKey: AnyCodable($0)] }
        default: nil
        }
    }

    private static func rawInput(of item: CodexItem) -> AnyCodable? {
        switch item.type {
        case "commandExecution": return item.command.map { AnyCodable(["command": $0]) }
        case "webSearch": return item.query.map { AnyCodable(["query": $0]) }
        case "mcpToolCall": return item.arguments.map { AnyCodable($0.plainValue) }
        default:
            guard let changes = item.changes, !changes.isEmpty else { return nil }
            let files: [any Sendable] = changes.map { change in
                ["path": change.path, "kind": change.kind?.type ?? "update", "diff": change.diff ?? ""] as [String: any Sendable]
            }
            return AnyCodable(["changes": files] as [String: any Sendable])
        }
    }

    /// 翻译 agentMessage delta 文本增量。
    static func translateDelta(_ text: String) -> SessionUpdate {
        .agentMessageChunk(.text(TextContent(text: text)))
    }
}

// MARK: - CodexConnection

/// CodexConnection：通过 SSH 直接与 Codex app-server 通信。
/// 实现 JSON-RPC 握手、thread/turn 管理和流式通知解析。
actor CodexConnection: AgentConnection {
    /// Turn：一轮对话，从发出 turn/start 起，到 Codex 报告结束或者 App 先结束它为止。
    nonisolated private struct Turn {
        let completion = BufferedCompletionSignal()
        /// turn/start 的回复里给的 ID，中断时要用。
        var id: String?
        /// 是否已经收到 turn/start 的回复。
        var isAnswered = false
        /// error 通知里说的原因，结束通知没有说明原因时用它。
        var reportedError: CodexError?
    }

    private let sshClient: SSHClient
    private var transport: SSHProcessTransport?
    private var routerTask: Task<Void, Never>?

    private var nextRpcId = 1
    private var pendingRPC: [Int: BufferedResponseBuffer<CodexRPCResponse>] = [:]

    private var threadId: String?
    /// thread 使用的模型和推理强度，发送用户选的模式时要一起带上。
    private var threadModel: String?
    private var threadReasoningEffort: String?

    private var currentTurn: Turn?
    /// App 先结束、Codex 还没报告结束的 turn。它们迟到的通知不能算到下一轮头上。
    private var endedTurnIds: Set<String> = []
    private var canceledTurnDrainSignal = BufferedCompletionSignal()
    private var isDrainingCanceledTurn = false
    private var canceledTurnDrainTask: Task<Void, Never>?

    private var updateHandler: (@Sendable (SessionUpdate) async -> Void)?
    private var disconnectHandler: (@Sendable () async -> Void)?
    /// 权限请求回调：由 DirectAgentSession 设置，桥接到 UI 审批流程。
    private var permissionRequestHandler: (@Sendable (ACPPermissionRequest) async -> Bool)?
    private(set) var configOptions: [SessionConfigOption] = []
    private(set) var modelsInfo: ModelsInfo?
    private(set) var modesInfo: ModesInfo?

    /// 共享的行迭代器 — AsyncThrowingStream 只支持单消费者，
    /// connect() 和 messageRouter 必须使用同一个 iterator。
    private var lineIterator: AsyncThrowingStream<String, Error>.AsyncIterator?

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

    /// Codex 的命令执行 / 文件修改审批以服务端 JSON-RPC 请求下发
    /// （item/commandExecution/requestApproval、item/fileChange/requestApproval），经此回调交给 App 权限 UI。
    func setPermissionHandler(_ handler: @escaping @Sendable (ACPPermissionRequest) async -> Bool) {
        permissionRequestHandler = handler
    }

    var agentSessionId: String? { threadId }

    func connect(cwd: String) async throws -> AgentConnectionInfo {
        try await connect(cwd: cwd, resumeSessionId: nil)
    }

    /// 从 thread/start 或 thread/resume 的响应中提取 thread ID。
    nonisolated static func threadId(from response: CodexRPCResponse) -> String? {
        guard response.error == nil,
              let result = response.result,
              case .object(let obj) = result,
              case .object(let thread) = obj["thread"],
              case .string(let tid) = thread["id"] else { return nil }
        return tid
    }

    /// 采用 thread/start 或 thread/resume 打开的 thread。被拒绝时返回 false。
    private func adoptThread(from response: CodexRPCResponse) -> Bool {
        guard let tid = Self.threadId(from: response) else { return false }
        threadId = tid
        threadModel = response.result?["model"]?.stringValue
        threadReasoningEffort = response.result?["reasoningEffort"]?.stringValue
        return true
    }

    func connect(cwd: String, resumeSessionId: String?) async throws -> AgentConnectionInfo {
        let proc = SSHProcessTransport(sshClient: sshClient, command: "codex app-server")
        try await proc.start()
        self.transport = proc

        // 正常模式：完整握手

        // 创建共享迭代器（AsyncThrowingStream 只允许单消费者）
        var iterator = proc.lines.makeAsyncIterator()

        // initialize 握手（从共享迭代器消费响应）
        let initResp = try await sendRPCWithIterator(.initialize(id: allocRpcId()), iterator: &iterator)
        if let error = initResp.error {
            throw ACPConnectionError.protocolError("Codex initialize failed: \(error.message ?? "unknown")")
        }

        // 发现可用 models、modes、skills
        let modelsResp = try await sendRPCWithIterator(
            CodexRPCRequest(id: allocRpcId(), method: "model/list", params: .object([:])),
            iterator: &iterator
        )
        let modesResp = try await sendRPCWithIterator(
            CodexRPCRequest(id: allocRpcId(), method: "collaborationMode/list", params: .object([:])),
            iterator: &iterator
        )
        let skillsResp = try await sendRPCWithIterator(
            CodexRPCRequest(id: allocRpcId(), method: "skills/list", params: .object([:])),
            iterator: &iterator
        )

        // 解析 models
        let modelsInfo = Self.parseModelsInfo(from: modelsResp)
        // 解析 modes
        let modesInfo = Self.parseModesInfo(from: modesResp)
        // 解析 skills → AvailableCommand
        let commands = Self.parseSkillsAsCommands(from: skillsResp)
        self.modelsInfo = modelsInfo
        self.modesInfo = modesInfo
        if case .array(let presets)? = modesResp.result?["data"] { modePresets = presets }

        // 恢复既有 thread（失败时退回新建）
        var resumed = false
        if let resumeSessionId, AgentSessionIdValidator.isSafe(resumeSessionId) {
            let resumeResp = try await sendRPCWithIterator(
                .threadResume(id: allocRpcId(), threadId: resumeSessionId, cwd: cwd),
                iterator: &iterator
            )
            if adoptThread(from: resumeResp) {
                resumed = true
            } else {
                print("[CodexConnection] thread/resume failed: \(resumeResp.error?.message ?? "no thread in response"); starting a new thread")
            }
        }

        // 创建 thread
        if !resumed {
            let threadResp = try await sendRPCWithIterator(.threadStart(id: allocRpcId(), cwd: cwd), iterator: &iterator)
            // 没有 thread 就没法对话，不能当作已经连上
            guard adoptThread(from: threadResp) else { throw CodexError(threadResp.error) }
        }

        // 保存 skills 为 availableCommands
        self.availableCommands = commands

        // 保存迭代器并启动消息路由
        self.lineIterator = iterator
        startMessageRouter()

        return AgentConnectionInfo(
            displayName: "Codex",
            models: modelsInfo,
            modes: modesInfo,
            configOptions: [],
            availableCommands: commands,
            resumed: resumed
        )
    }

    func sendPrompt(_ text: String) async throws -> StopReason {
        guard let tid = threadId else {
            throw ACPConnectionError.notConnected
        }
        if isDrainingCanceledTurn {
            try await canceledTurnDrainSignal.wait()
        }
        // 还没发出去就已经取消了
        try Task.checkCancellation()

        // 将 pending model/mode 随 turn/start 一起发送
        let turn = Turn()
        currentTurn = turn
        let mode = pendingMode.map { collaborationMode($0) }
        pendingMode = nil
        let model = pendingModel
        pendingModel = nil
        var turnId: String?
        do {
            let response = try await sendRPC(.turnStart(
                id: allocRpcId(),
                threadId: tid,
                text: text,
                model: model,
                collaborationMode: mode
            ))
            if let error = response.error { throw CodexError(error) }
            turnId = response.result?["turn"]?["id"]?.stringValue
        } catch {
            // 这一轮没有开始，不会再有 turn/completed
            await finish(turn, error: error)
        }

        if isCurrent(turn) {
            currentTurn?.id = turnId
            currentTurn?.isAnswered = true
        } else if isDrainingCanceledTurn {
            // 等回复的时候用户已经取消，现在才知道要停哪一轮
            await interruptCanceledTurn(id: turnId)
        }

        // 等待 turn/completed 通知
        try await turn.completion.wait()
        return .endTurn
    }

    func cancelPrompt() async {
        guard let turn = currentTurn else { return }
        canceledTurnDrainSignal = BufferedCompletionSignal()
        isDrainingCanceledTurn = true
        await finish(turn, error: CancellationError())
        // 还没有回复时不知道要停哪一轮，由 sendPrompt 收到回复后再停
        if turn.isAnswered {
            await interruptCanceledTurn(id: turn.id)
        }
    }

    func disconnect() async {
        routerTask?.cancel()
        routerTask = nil
        await transport?.close()
        transport = nil
    }

    // MARK: - JSON-RPC

    private func allocRpcId() -> Int {
        let id = nextRpcId
        nextRpcId += 1
        return id
    }

    /// 发送 RPC 请求并通过共享迭代器等待响应（用于 connect 阶段）。
    private func sendRPCWithIterator(
        _ request: CodexRPCRequest,
        iterator: inout AsyncThrowingStream<String, Error>.AsyncIterator
    ) async throws -> CodexRPCResponse {
        guard let transport else { throw ACPConnectionError.notConnected }

        let data = try JSONEncoder().encode(request)
        guard let json = String(data: data, encoding: .utf8) else {
            throw ACPTransportError.encodingFailed
        }
        try await transport.writeLine(json)

        let decoder = JSONDecoder()
        let expectedId = request.id

        while let line = try await iterator.next() {
            guard line.hasPrefix("{"),
                  let lineData = line.data(using: .utf8) else { continue }

            guard let msg = try? decoder.decode(CodexRPCMessage.self, from: lineData) else {
                continue
            }

            switch msg {
            case .response(let resp) where resp.id == expectedId:
                return resp
            case .response:
                // 非预期的响应，忽略
                continue
            case .notification:
                // 握手阶段的通知，忽略
                continue
            case .request(let req):
                // 握手阶段不应出现服务端请求；仍按默认策略回复，避免对端阻塞
                await write(CodexServerRequestBridge.defaultResponse(for: req))
            }
        }

        let diag = transport.diagnosticLog.summary
        let suffix = diag.isEmpty ? "" : " Diagnostics: \(diag)"
        throw ACPConnectionError.protocolError("Codex exited without responding to RPC id=\(expectedId).\(suffix)")
    }

    /// 发送 RPC 请求并等待响应（消息路由已启动后使用）。
    private func sendRPC(_ request: CodexRPCRequest) async throws -> CodexRPCResponse {
        guard let transport else { throw ACPConnectionError.notConnected }

        let id = request.id
        let data = try JSONEncoder().encode(request)
        guard let json = String(data: data, encoding: .utf8) else {
            throw ACPTransportError.encodingFailed
        }
        let buffer = BufferedResponseBuffer<CodexRPCResponse>()
        pendingRPC[id] = buffer

        Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            await self?.timeoutRPC(id: id)
        }

        do {
            try await transport.writeLine(json)
        } catch {
            pendingRPC.removeValue(forKey: id)
            await buffer.fail(error)
        }

        return try await buffer.wait()
    }

    private func timeoutRPC(id: Int) async {
        if let buffer = pendingRPC.removeValue(forKey: id) {
            await buffer.fail(ACPConnectionError.timeout)
        }
    }

    // MARK: - 消息路由

    /// 启动消息路由（从共享迭代器继续消费）。
    private func startMessageRouter() {
        guard var iterator = lineIterator else { return }
        let decoder = JSONDecoder()

        routerTask = Task { [weak self] in
            do {
                while let line = try await iterator.next() {
                    guard let self else { return }
                    guard line.hasPrefix("{"),
                          let data = line.data(using: .utf8) else { continue }

                    guard let msg = try? decoder.decode(CodexRPCMessage.self, from: data) else {
                        continue
                    }

                    await self.handleMessage(msg)
                }
                // 流结束 = 进程退出
                await self?.handleDisconnect()
            } catch {
                await self?.handleDisconnect()
            }
        }
    }

    /// 处理单条消息。
    private func handleMessage(_ msg: CodexRPCMessage) async {
        switch msg {
        case .response(let resp):
            if let buffer = pendingRPC.removeValue(forKey: resp.id) {
                await buffer.succeed(resp)
            }

        case .notification(let notif):
            await handleNotification(notif)

        case .request(let req):
            // 审批会等待用户操作，放到独立任务中，避免阻塞消息路由（期间仍需处理通知）
            Task { [weak self] in
                await self?.handleServerRequest(req)
            }
        }
    }

    /// 处理 Codex 服务端请求：审批类交给权限 UI，其余按默认策略回复。
    private func handleServerRequest(_ req: CodexServerRequest) async {
        guard let permRequest = CodexServerRequestBridge.permissionRequest(for: req) else {
            await write(CodexServerRequestBridge.defaultResponse(for: req))
            return
        }
        let approved = await permissionRequestHandler?(permRequest) ?? false
        await write(CodexServerRequestBridge.approvalResponse(for: req, approved: approved))
    }

    /// 写出一条消息，不等回复。
    private func write(_ message: some Encodable) async {
        guard let transport,
              let data = try? JSONEncoder().encode(message),
              let json = String(data: data, encoding: .utf8) else { return }
        try? await transport.writeLine(json)
    }

    /// 处理通知消息，翻译为 SessionUpdate。
    private func handleNotification(_ notif: CodexNotification) async {
        switch notif.method {
        case "item/started":
            guard let item = try? notif.decodeItemParams() else { return }
            if let update = CodexMessageTranslator.translateItemStarted(item) {
                await updateHandler?(update)
            }

        case "item/completed":
            guard let item = try? notif.decodeItemParams() else { return }
            if let update = CodexMessageTranslator.translateItemCompleted(item) {
                await updateHandler?(update)
            }

        case "item/agentMessage/delta":
            guard let delta = try? notif.decodeDelta(), !delta.isEmpty else { return }
            let update = CodexMessageTranslator.translateDelta(delta)
            await updateHandler?(update)

        case "turn/started", "turn/completed", "error":
            // 子 agent 会用别的 threadId 发同样的通知。老版本可能不带 threadId，缺失按自己的处理
            guard notif.threadId == nil || notif.threadId == threadId else { return }
            await handleTurnNotification(notif)

        case "thread/tokenUsage/updated", "account/rateLimits/updated",
             "thread/started", "thread/status/changed",
             "serverRequest/resolved":
            // 信息性通知，静默忽略
            break

        default:
            #if DEBUG
            print("[CodexConnection] Unknown notification: \(notif.method)")
            #endif
        }
    }

    /// 处理自己这个 thread 的 turn 通知。
    private func handleTurnNotification(_ notif: CodexNotification) async {
        // App 已经先结束的一轮，不能影响当前这一轮
        let isEnded = notif.turnId.map { endedTurnIds.contains($0) } ?? false

        switch notif.method {
        case "turn/started":
            // 真正开始之前的中断会被拒绝，所以已经取消的一轮开始时要再停一次
            if isEnded { await interruptCanceledTurn(id: notif.turnId) }

        case "turn/completed":
            if let id = notif.turnId { endedTurnIds.remove(id) }
            if isDrainingCanceledTurn {
                await finishCanceledTurnDrainIfNeeded()
            } else if !isEnded, let turn = currentTurn {
                let failure = notif.turnFailure
                await finish(turn, error: failure.map { $0.reason == nil ? turn.reportedError ?? $0 : $0 })
            }

        case "error":
            guard !isEnded, let error = notif.finalError, let turn = currentTurn else { return }
            currentTurn?.reportedError = error
            // 后面一般紧跟着 turn/completed；如果这一轮还没开始就出错，就等不到它，由 App 来结束
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                await self?.endFailedTurn(turn, error: error)
            }

        default:
            break
        }
    }

    /// 处理断开连接。
    private func handleDisconnect() async {
        if isDrainingCanceledTurn {
            isDrainingCanceledTurn = false
            canceledTurnDrainTask?.cancel()
            canceledTurnDrainTask = nil
            await canceledTurnDrainSignal.fail(ACPConnectionError.disconnected)
        }
        if let turn = currentTurn {
            await finish(turn, error: ACPConnectionError.disconnected)
        }
        for (_, buffer) in pendingRPC {
            await buffer.fail(ACPConnectionError.disconnected)
        }
        pendingRPC.removeAll()
        await disconnectHandler?()
    }

    // MARK: - Turn 的结束

    private func isCurrent(_ turn: Turn) -> Bool {
        currentTurn?.completion === turn.completion
    }

    /// 结束当前这一轮，让 sendPrompt 返回。`error` 为 nil 表示正常完成。
    private func finish(_ turn: Turn, error: (any Error)?) async {
        guard isCurrent(turn) else { return }
        currentTurn = nil
        if let error {
            await turn.completion.fail(error)
        } else {
            await turn.completion.succeed()
        }
    }

    /// 报错以后没有等到 turn/completed，由 App 来结束这一轮。
    private func endFailedTurn(_ turn: Turn, error: CodexError) async {
        guard isCurrent(turn) else { return }
        if let id = currentTurn?.id { endedTurnIds.insert(id) }
        await finish(turn, error: error)
    }

    /// 让 Codex 停下用户取消的一轮。它报告结束之前下一条提示先等着，最多 1 秒。
    private func interruptCanceledTurn(id: String?) async {
        if isDrainingCanceledTurn {
            canceledTurnDrainTask?.cancel()
            canceledTurnDrainTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                await self?.finishCanceledTurnDrainIfNeeded()
            }
        }
        guard let id, let threadId else { return }
        endedTurnIds.insert(id)
        await write(CodexRPCRequest.turnInterrupt(id: allocRpcId(), threadId: threadId, turnId: id))
    }

    private func finishCanceledTurnDrainIfNeeded() async {
        guard isDrainingCanceledTurn else { return }
        isDrainingCanceledTurn = false
        canceledTurnDrainTask?.cancel()
        canceledTurnDrainTask = nil
        await canceledTurnDrainSignal.succeed()
    }

    // MARK: - Model / Mode 解析

    /// 从 model/list 响应解析 ModelsInfo。
    /// Codex 返回格式：{ data: [{ id, displayName, description, isDefault, ... }] }
    private static func parseModelsInfo(from response: CodexRPCResponse) -> ModelsInfo? {
        guard let result = response.result,
              case .object(let obj) = result,
              case .array(let dataArr) = obj["data"] else { return nil }

        var models: [ModelInfo] = []
        var currentModelId = ""

        for item in dataArr {
            guard case .object(let modelObj) = item,
                  case .string(let id) = modelObj["id"] else { continue }
            let displayName: String
            if case .string(let name) = modelObj["displayName"] { displayName = name }
            else { displayName = id }
            let description: String?
            if case .string(let desc) = modelObj["description"] { description = desc }
            else { description = nil }

            models.append(ModelInfo(modelId: id, name: displayName, description: description))

            // isDefault 标记当前模型
            if case .bool(let isDefault) = modelObj["isDefault"], isDefault {
                currentModelId = id
            }
        }

        guard !models.isEmpty else { return nil }
        if currentModelId.isEmpty { currentModelId = models[0].modelId }
        return ModelsInfo(currentModelId: currentModelId, availableModels: models)
    }

    /// 从 collaborationMode/list 响应解析 ModesInfo。
    /// Codex 返回格式：{ data: [{ name, mode, ... }] }
    private static func parseModesInfo(from response: CodexRPCResponse) -> ModesInfo? {
        guard let result = response.result,
              case .object(let obj) = result,
              case .array(let dataArr) = obj["data"] else { return nil }

        var modes: [ModeInfo] = []
        let currentModeId = "default"

        for item in dataArr {
            guard case .object(let modeObj) = item,
                  case .string(let mode) = modeObj["mode"] else { continue }
            let name: String
            if case .string(let n) = modeObj["name"] { name = n }
            else { name = mode }
            modes.append(ModeInfo(id: mode, name: name))
        }

        guard !modes.isEmpty else { return nil }
        return ModesInfo(currentModeId: currentModeId, availableModes: modes)
    }

    // MARK: - Model / Mode 切换

    /// 待发送的 model（下次 turn/start 时生效）。
    private var pendingModel: String?

    /// 设置 model（Codex 的 model 切换通过 turn/start 参数传递，不是独立 RPC）。
    func setModel(modelId: String) {
        pendingModel = modelId
        threadModel = modelId
        if let modelsInfo {
            self.modelsInfo = ModelsInfo(
                currentModelId: modelId,
                availableModels: modelsInfo.availableModels
            )
        }
    }

    /// 待发送的 mode（下次 turn/start 时生效）。
    private var pendingMode: String?
    /// collaborationMode/list 给出的模式，里面可能指定了模型和推理强度。
    private var modePresets: [AnyCodableJSON] = []

    /// 刚选的模型优先，其次是模式自己指定的，都没有就沿用 thread 现在的。
    private func collaborationMode(_ modeId: String) -> CodexCollaborationMode {
        let preset = modePresets.first { $0["mode"]?.stringValue == modeId }
        return CodexCollaborationMode(
            mode: modeId,
            model: pendingModel ?? preset?["model"]?.stringValue ?? threadModel ?? modelsInfo?.currentModelId,
            reasoningEffort: preset?["reasoning_effort"]?.stringValue ?? threadReasoningEffort
        )
    }

    /// 设置 mode（同 model，通过 turn/start 参数传递）。
    func setMode(modeId: String) {
        pendingMode = modeId
        if let modesInfo {
            self.modesInfo = ModesInfo(
                currentModeId: modeId,
                availableModes: modesInfo.availableModes
            )
        }
    }

    // MARK: - Skills

    /// 可用的 skills（转换为 AvailableCommand 供 UI 展示）。
    private(set) var availableCommands: [AvailableCommand] = []

    /// 从 skills/list 响应解析 AvailableCommand 列表。
    /// Codex 返回格式：{ data: [{ cwd, skills: [{ name, description, shortDescription, ... }] }] }
    private static func parseSkillsAsCommands(from response: CodexRPCResponse) -> [AvailableCommand] {
        guard let result = response.result,
              case .object(let obj) = result,
              case .array(let dataArr) = obj["data"] else { return [] }

        var commands: [AvailableCommand] = []
        for item in dataArr {
            guard case .object(let cwdObj) = item,
                  case .array(let skills) = cwdObj["skills"] else { continue }
            for skill in skills {
                guard case .object(let skillObj) = skill,
                      case .string(let name) = skillObj["name"] else { continue }
                // 优先用 shortDescription，fallback 到 description
                let desc: String
                if case .string(let sd) = skillObj["shortDescription"], !sd.isEmpty {
                    desc = sd
                } else if case .string(let d) = skillObj["description"] {
                    desc = String(d.prefix(100))
                } else {
                    desc = name
                }
                commands.append(AvailableCommand(name: name, description: desc))
            }
        }
        return commands
    }
}
