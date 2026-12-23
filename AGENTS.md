# ConchTalk Development Guide

## 测试规范

- **所有测试 case（包括现有的和新增的）都应尽可能在测试服务器上进行测试**
- 测试服务器连接信息见本地 memory（`reference_test_server.md`），不要将凭据写入代码或提交到 git

## Project Overview

ConchTalk 是一个运行在 iOS 上的 AI 个人助手应用，通过 SSH 连接远端服务器作为计算资源，借助用户自有 AI API 和 Tool Calling，以自然语言驱动完成各类任务——数据处理、文件操作、网页爬取、系统运维、编码协作等。应用不提供账号、订阅、托管 AI 网关或云同步；联网搜索为可选的用户自有 Brave Search 路线。除常规 agentic loop 外，应用还支持通过 ACP 协议直连远端编码代理（如 OpenCode、Gemini CLI、Kimi CLI、OpenClaw、Qwen Code）。

## Tech Stack

- **语言**: Swift 6（strict concurrency: `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`）
- **UI**: SwiftUI
- **持久化**: SwiftData
- **SSH**: Citadel 0.12.1（基于 SwiftNIO SSH；临时以本地包 vendored 于 `Vendor/`，swift-nio-ssh 打了 GHSA-998x-vgvp-xwpc 补丁，恢复上游步骤见 `Vendor/README.md`）
- **AI 接入**: 用户自有 API（OpenAI Compatible / OpenAI Responses / Anthropic / Google Gemini）、Apple Foundation Models on Private Cloud Compute（iOS 27+，`RoutingAIService` 按设置路由，PCC 不可用时改走自有端点）+ ACP Direct Mode
- **构建**: Xcode project（`PBXFileSystemSynchronizedRootGroup`，Sources/ 下文件自动包含）
- **部署目标**: iOS 26+

## Architecture: MVVM + Clean Architecture

```
Sources/
├── App/                    # 入口 & 依赖装配
│   └── DependencyContainer # 全局依赖注册
├── Domain/                 # 纯业务逻辑（不依赖框架）
│   ├── Entities/           # 值类型实体（struct, Sendable）
│   ├── Protocols/          # 抽象契约
│   └── UseCases/           # 用例
├── Data/                   # 基础设施实现
│   ├── ACP/                # ACP 直连代理传输与会话
│   ├── BackgroundTask/     # 后台任务编排（Coordinator 模式）
│   ├── Chat/               # ChatMessageRepository 等聊天数据层
│   ├── Context/            # Token 预算与上下文压缩
│   ├── Memory/             # 每台服务器的长期记忆
│   ├── Network/            # API 调用
│   ├── Persistence/        # SwiftData Models + SwiftDataStore
│   ├── Security/           # Keychain
│   ├── Settings/           # UserDefaults
│   ├── Skills/             # Skill 加载与激活管理
│   ├── Speech/             # 语音识别与音频权限
│   ├── SSH/                # NIOSSHClient, SSHSessionManager
│   └── Tools/              # AI 工具实现（ToolProtocol）
├── Presentation/           # UI 层
│   ├── Chat/               # 聊天页
│   ├── ServerList/         # 服务器列表
│   ├── ServerSetup/        # 服务器配置
│   ├── Settings/           # 设置页
│   └── Shared/             # 公共组件
└── Resources/              # 资源文件
```

## Core Conventions

### 模块化与测试
- **所有功能尽可能模块化**，避免耦合，不要写太大或太复杂的模块。每个模块职责单一、边界清晰，便于独立理解和替换
- **每个模块都要有对应的测试**。编译和运行测试时不允许有任何警告（warnings）

### Swift 类型选择
- Domain entities → `struct`（值类型，`Sendable`）
- SwiftData models → `@Model class`，放 `Data/Persistence/Models/`，提供 `toDomain()` / `fromDomain()` 转换
- `SwiftDataStore` → `@ModelActor actor`（线程安全持久化）
- SSH 客户端 → `actor`（`NIOSSHClient`）
- ViewModels → `@Observable class`

### 跨平台兼容
- 使用 `#if os(iOS)` 守卫 iOS-only API（`navigationBarTitleDisplayMode`, `textInputAutocapitalization`, `keyboardType`）
- 使用 `Color.secondary.opacity(x)` 代替 `Color(.systemGrayN)`

### 多语言（i18n）

应用支持三种语言：English、中文、日本語，用户可在设置中切换。

- **UI 文本必须走 `String(localized:bundle:)`**，bundle 传 `LanguageSettings.currentBundle`
- 所有用户可见字符串在 `Localizable.xcstrings` 中维护
- **Tool 的 `description` 和参数 `description`** 用英文（给 AI 模型读的，不是给用户看的）
- **Tool 返回给用户的 `message` / `explanation`** 应使用 `"in the user's language"` 让 AI 按用户语言输出，而非硬编码某种语言
- 固定展示名（如语言名称 "English" / "中文" / "日本語"）不做本地化

### 注释规范
- 每个文件首行：`/// 文件说明：ClassName，一句话描述。`
- 类型声明前：`/// ClassName：\n/// 多行说明。`
- 关键实现细节用行内注释
- 代码注释使用中文（跟随项目主语言）

## Tool 开发规范

### 核心原则：职责单一 + 安全分级

每个 Tool 只做自己职责范围内的事。**如果需要执行不属于自己职责的 SSH 命令（如安装依赖），必须返回提示信息让 AI 通过 `execute_ssh_command` 走标准确认流程，绝不自行执行。**

### 新建 Tool 检查清单

1. **实现 `ToolProtocol`**，放在 `Sources/Data/Tools/`
2. **`validateSafety` 必须正确分级**：
   - `.safe` — 纯读取/探测操作（`ls`, `cat`, 系统信息）
   - `.needsConfirmation` — 任何写入/变更操作（写文件、杀进程、管理服务）
   - `.forbidden` — 高危操作（`rm -rf /`, `mkfs`）
3. **`sshClient.execute()` 调用准则**：
   - 读取/探测类调用 → 可以直接用 `sshClient.execute()`
   - 变更类调用 → 必须是 Tool 自身职责范围内的操作，且 `validateSafety` 已标记为 `.needsConfirmation`
   - 超出自身职责的变更操作 → 返回提示 JSON（含 `status` + `message` + 建议命令），让 AI 走 `execute_ssh_command`
4. **注册到 `DependencyContainer`** 的 `ToolRegistry`
5. **参数 schema** 遵循 OpenAI function calling 格式

### Tool 安全分级速查

| SafetyLevel | 含义 | 示例 |
|---|---|---|
| `.safe` | 无副作用，自动执行 | `read_file`, `list_directory`, `get_system_info` |
| `.needsConfirmation` | 有副作用，需用户确认 | `execute_ssh_command`, `write_file`, `start_long_running_command`, `start_interactive_session`, `send_input`（含危险关键词时） |
| `.forbidden` | 禁止执行 | `rm -rf /`, `mkfs` |

### PermissionLevel 权限叠加

`PermissionLevel` 会对 Tool 的 `SafetyLevel` 做二次映射：
- **strict**: `.safe` → `.needsConfirmation`（所有操作都要确认）
- **standard**: 原样保留
- **permissive**: `.needsConfirmation` → `.safe`（写操作也自动执行）

### SSH 命令执行规则

所有远端命令必须通过以下 Tool 执行：
- `execute_ssh_command` — 非交互式命令
- `start_interactive_session` + `send_input` — 交互式命令（需要 stdin 输入的程序）
- `start_long_running_command` — 长运行后台任务

禁止绕过 Tool 直接调用 `sshClient.execute()` 来运行用户请求的命令——这会跳过安全分级和用户确认流程。

交互式程序（vim、htop 等）如有专用 Tool（如 write_file 替代 vim），优先使用专用 Tool。exec channel 的超时机制（120 秒）作为兜底保障。

## Skill 开发规范

### 什么是 Skill

Skill 是 Markdown 格式的策略编排模板，用于引导 AI 分阶段执行复杂运维任务。放在 `Sources/Resources/Skills/` 目录下，app 启动时自动加载。

### 文件格式

```markdown
---
name: my-skill
displayName: 我的 Skill
description: 一句话英文描述，供 AI 判断是否匹配
triggers:
  - "触发词1"
  - "trigger word"
---

# Skill 标题

阶段化的指引内容...
```

### 编写要点

- **description 用英文**（给 AI 模型读的）
- **content 中的用户交互文本**用 "in the user's language" 让 AI 自适应
- 每个阶段末尾要求 AI "report results and wait for confirmation"
- 包含失败处理指引
- Skill 长度不做硬性限制，但应尽量精简，避免冗余内容

## 核心调用链

### 普通模式（AI Agent Loop）

```
用户发送消息:
ChatViewModel.sendMessage()
  → SwiftDataStore.addMessage()                      [先存好，任务从数据库读取它之前的对话]
    → TaskExecutionCoordinator.enqueueTask()         [按发送的先后；撤回或断开连接后不再入队]
      → PerServerTaskQueue.enqueue()
      → startNextTask()                              [没有任务在执行时才启动]
        → TaskLifecycleManager.registerTask()
        → TaskExecutionContextFactory.makeTaskTools() / getSSHClient() / resolvePermissionLevel()
        → ExecuteNaturalLanguageCommandUseCase.execute()

AI 循环（每轮）:
ExecuteNaturalLanguageCommandUseCase
  → AIServiceProtocol.sendMessageStreaming()         [调 AI API]
  → 解析响应 → case .toolCall:
    → ToolSafetyGate.evaluate()                      [安全分级校验]
      → if needsConfirmation → coordinator 内部挂起等待审批
    → StreamingToolExecutor.execute()                [流式执行工具]
      → SSH 类工具: NIOSSHClient.executeStreaming() [SSH 远端执行]
      → web_search: Brave Search API                [使用用户 Key 直连]
  → case .text → 循环结束，返回消息
  → ChatMessageRepository.appendMessages()           [持久化]
  → ChatMessageRepository.moveMessagesToEnd()        [排队的消息移到这次写下的内容后面，聊天记录的先后就是执行的先后]
  → TaskExecutionCoordinator.startNextTask()         [执行下一条排队的消息]
```

### 直连代理模式（Direct Agent）

```
连接:
DirectSessionCoordinator.connect(agent:cwd:sshClient:)
  → DirectAgentSession.connect(cwd:)
    → 按代理类型路由:
      ClaudeCodeConnection   → SSHProcessTransport（启动 CLI 进程）
      ACPAgentConnection     → SSHACPTransport → ACPClientConnection（ACP 握手，Grok 还要先登录）
    → 代理没有登录 → AgentSignInError                 [写明是哪个代理、在服务器上怎么登录]

发送消息:
ChatViewModel.sendMessage() [直连代理时]
  → ChatViewModel.sendToDirectAgent()                [代理还在忙时先排队：只在界面上，发出时才保存]
  → DirectSessionCoordinator.sendPrompt()
    → DirectAgentSession.sendPrompt()
      → ClaudeCodeConnection / ACPAgentConnection 写入
      → 消息路由器异步消费输出 → updateHandler → AgentStreamEvent.from(update)
        → yield(.streamUpdate)                        [进行中的内容]
    → 一轮结束、取消或断线 → yield(.turnReady)        [代理说的话和执行的步骤，按发生的顺序；没做完就停下时加上原因]
  → ChatViewModel 收到事件 → 更新 UI 并保存
    → 代理空闲了 → sendNextQueuedDirectMessage()     [发出下一条排队的消息]
    → 会话先结束 → returnQueuedDirectMessages()      [没发出的文字放回输入框，不交给普通 AI 或别的代理]

断开、连接失败或取消:
DirectAgentSession.disconnect()，或 connect() 出错时
  → SSHProcessTransport / SSHACPTransport.close()
    → RemoteAgentProcess.end()                        [只结束本次启动的代理和它启动的进程，按启动时报告的进程号和启动时间核对]
```

### 后台任务管理

```
TaskExecutionCoordinator [编排，App 级单例]
  → PerServerTaskQueue       — 按服务器 FIFO 排队
  → TaskLifecycleManager     — 注册/取消/等待任务
  → TaskStreamingStateStore  — 流式状态快照 + 观察者分发（含进行中的工具步骤 ActiveToolStep）
  （审批续体 + 双层超时防御、任务完成后处理均为 coordinator 内部实现）

前台恢复:
TaskExecutionCoordinator.onForegroundResume()
  → reconcileExpired()                               [清理过期审批与代理连接]
```

### SSH 连接与命令执行

```
SSHSessionManager.ensureConnected(to:)
  → NIOSSHClient.connect()
    → Citadel.Client(host:port:username:).connect()
    → startKeepAlive()
  → detectAndSaveSystemProfile()                    [uname 探测 + 持久化]

命令执行:
NIOSSHClient.run(command:timeout:onOutput:)
  → RemoteCommandSupervisor.wrap()                  [远端超时、进程组、优先使用 bash]
  → Citadel exec channel → 流式输出 → RemoteCommandResult（退出码、耗时、结束方式）
```

### 消息持久化

```
ChatMessageRepository
  → appendMessage() / appendMessages() / appendSystemMessage()
    → SwiftDataStore.addMessage()                   [SwiftData 写入]
  → fetchMessages(forServer:)
    → SwiftDataStore.fetchMessages()                [SwiftData 读取]

上下文过滤:
ExecuteNaturalLanguageCommandUseCase.currentContext()
  → 从最后一个 contextBreak 之后，或最后一份交接说明开始，作为对话历史
```

### 长期记忆

```
读取:
TaskExecutionContextFactory.buildServerContext()
  → MemoryService.promptSection()                  [整份清单放进提示词；上一段对话还在整理时最多等 8 秒]

写入:
用户要求: MemoryWriteTool → MemoryService.remember() / forget()    [来源 user，自动整理不能删]
自动整理: 清理上下文（ChatViewModel.triggerContextBreak）或压缩（ContextCompactor.compact）
  → MemoryService.learn() → MemoryExtraction       [带上已有事实和用户删掉的事实，再请求一次模型，来源 learned]
  → MemoryContentPolicy                            [密码、密钥一律不存]

删除: ServerMemoryView / MemoryWriteTool → MemoryService.delete()   [记下是用户删的，同一段对话不再记回来]
```

等模型回复时，用户可能改动记忆、全部删除或关掉自动整理。`MemoryService.updateFacts()` 在保存前重新核对，清单变了就再问一次。新的事实没有全部存下时，不删旧的。自动记下的事实，时间算对话结束的时候：过后重试一段旧对话，不会盖掉更晚的事实。

任务专用的工具要通过 `makeTaskTools()` 同时交给工具表和 AI 服务：模型看到的工具来自 AI 服务，只加进工具表的工具模型不知道。

### 用户自有 AI 路线

```
SettingsView
  → AISettings.save()                              [endpoint/model/format 存 UserDefaults]
  → KeychainService.saveAPIKey()                  [API key 存 Keychain]

普通 AI 请求:
RoutingAIService                                  [按设置选择服务；选了 Apple PCC 时走 PCCAIService，失败时按 PCCRecovery 重试，或改走下面的自有端点]
  → UserAIService.currentConfig()
  → 强制读取用户配置的 endpoint/API key/model
  → APIFormatStrategy                             [按接口格式生成请求、解析响应；端点拒绝某个参数时给出替代写法]
  → AIRequestExecutor                             [设备直连用户选择的 AI 服务商，按 RetryPolicy 重试，用 StrategyMemory 记住被拒绝过的写法]

不存在 ConchTalk 托管 endpoint、登录 token、订阅权限或平台兜底路线。
```

### 软删除规范

所有实体删除操作使用软删除（`isDeleted = true`），不直接调用 `modelContext.delete()`：
- 删除时设置 `modifiedAt` 并保留 tombstone，供本地恢复与延迟物理清理
- 所有 UI 层 fetch 方法过滤 `isDeleted == false`
- `upsertSystemProfile` 写入时恢复软删除记录（`isDeleted = false`）
- 所有 insert 方法（`saveServer`/`addMessage`/`addMessages` 等）检查同 ID 软删除记录，恢复而非新建
- `deleteGroup` 先解除下属 server 的 group 引用并更新本地修订字段
- 物理清理由本地持久化维护流程执行（30 天保留期）

## 后台保活机制

- **主层**：`LiveActivityManager` 通过 ActivityKit 启动 Live Activity，在锁屏/灵动岛显示任务状态，触发系统给予更长后台运行时间
- **兜底层**：原生 30 秒后台任务（`BGProcessingTask` / `beginBackgroundTask`），在 Live Activity 不可用时生效

## 详细架构与能力说明

产品能力、架构流程、功能亮点和对外描述统一维护在 `README.md`。如需更新产品文案、功能列表、运行链路或架构概览，只修改 README，不要在这里复制一份。

这里仅保留对开发协作有帮助、但不适合放在 README 里的约定：

- 新增或调整功能时，同时检查 README 是否需要同步
- 新增工具时，除了实现和注册，也要更新 README 中的工具与能力说明
- 当 AI / SSH / ACP 主流程变化时，README 的“架构流程”必须同步更新
- 当功能下线、重命名或行为变化时，先删 README 旧描述，再补新描述，避免历史堆积

## Git 工作流

- 主分支: `main`
- Commit message 使用中文，描述变更内容
- 不要提交 `.env`、密钥等敏感文件
- **`docs/` 目录绝不提交到 git**（plans、specs、mockups 等仅本地保留）
- **绝对不要自动 commit**，所有 commit 由用户手动执行

## 文档维护

当发生以下变更时，必须同步更新项目 README：
- 大的逻辑变动或 breaking change
- 新增用户可感知的 feature
- 架构层面的调整（如新增/移除模块、协议变更）
- AI 接入方式变化（云端代理 / 自定义 API / ACP 直连）
- Tool 集合或安全模型变化

README 是项目对外的第一印象，保持与代码同步。

## Common Pitfalls

- `PBXFileSystemSynchronizedRootGroup` 意味着 Sources/ 下新文件自动加入编译，无需手动拖入 Xcode
- Swift 6 strict concurrency 下，跨 actor 边界传递的类型必须是 `Sendable`
- Citadel SSH 命令执行返回的字符串可能包含 ANSI 转义序列，需用 `strippingANSIEscapes()` 清理
- `ShellChannel` 对非零 exit code 可能抛异常，探测类命令用 `|| true` 兜底
- Apple PCC 用到的权限 `com.apple.developer.private-cloud-compute` 要向 Apple 申请，App ID 获批之前无法给真机版和发布版签名
