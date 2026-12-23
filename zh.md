# ConchTalk 中文说明

[English README](./README.md)

ConchTalk 是一个运行在 iOS 上的 AI 个人助手应用。它通过 SSH 连接你自己的远程服务器，把这些机器作为个人计算环境来使用。

它面向自然语言驱动的远程工作流，例如：服务器运维、文件处理、网页抓取、数据处理以及编码协作。应用负责在 AI、SSH、工具调用和远程代理直连之间完成统一编排。

ConchTalk 完全采用用户自有服务路线，不运营任何 ConchTalk 后端：不包含 ConchTalk 账号或登录、订阅或计费系统、托管的 AI/搜索网关、请求中继或云同步。用户必须配置自己的 AI endpoint、API key 和 model，普通 AI 请求由 App 直接发送给用户选择的服务商。在 iOS 27 或更高版本上，也可以改用 Apple 私有云计算（Private Cloud Compute），不需要 API key。

## App Store 下载

- App Store：https://apps.apple.com/app/conchtalk/id6759644121

## 核心特性

- 以 SSH 为核心，面向你自己控制的远程机器
- 支持多步 AI Agent Loop 与 Tool Calling
- 支持上下文隔离的并行 subagent 与预置专业角色
- 内置读 / 写 / 高危操作安全分级
- 支持后台任务继续执行、排队与恢复
- 支持兼容远程编码代理的直连模式
- 每台服务器有自己的记忆，可以查看、更正、删除，也可以关掉自动记
- 支持语音输入，基于设备端语音识别与静默检测
- 支持 English / 中文 / 日本語 多语言界面
- 不运营 ConchTalk 后端，不含账号/登录、订阅、托管网关、请求中继或云同步
- 可选使用用户自有的 Brave、Exa、AnySearch 或 Tavily 服务，实现实时联网搜索
- 服务器信息、聊天记录、记忆、SSH 凭据和 AI 凭据均采用本地存储
- 把已完成的对话保存为操作手册（可复用的 Skill），从列表再次运行，或通过 Siri 与快捷指令启动

## 连接模式

ConchTalk 当前支持两种工作模式：

1. **用户自有 AI API**
   用户必须配置自己的 endpoint、API key 和 model。原生支持四种接口格式：OpenAI 兼容的 Chat Completions、OpenAI Responses、Anthropic Messages、Google Gemini。不存在 ConchTalk 托管的兜底路线。在支持 Apple 智能的 iOS 27 或更高版本设备上，可以用 **Apple 私有云计算**代替 endpoint。
2. **直连代理模式**
   如果远程服务器上已存在兼容代理，ConchTalk 可以直接通过 SSH 与该代理通信，无需在服务器上安装任何守护进程或中继服务。14 天内重新连接会恢复上一次代理会话（ACP `session/resume` / `session/load`、Claude Code `--resume`、Codex `thread/resume`），清除上下文则开始新会话；ACP 代理上报 `usage_update` 时，直连设置面板会显示代理上下文窗口的占用情况。代理调用工具的步骤在每轮结束后仍留在聊天里，显示方式与 ConchTalk 自己的步骤相同，但不会发给 ConchTalk 自己使用的模型。
   代理还在工作时发的消息会先排队，每轮结束后发出一条，发出之前可以撤回；会话先结束时，没发出的文字会回到输入框。
   代理还没有在服务器上登录时，会告诉用户怎么登录；代理没做完就停下时（例如达到 token 上限），聊天里会写明原因。

当前代码内置支持或可探测的代理（列表非穷举），例如：

- **Claude Code**、**Codex** —— 通过各自的原生协议接入
- **OpenCode**、**Gemini CLI**、**GitHub Copilot**、**Cursor**、**Grok Build**、**Google Antigravity**、**Kilo Code**、**Amp**（通过 `amp-acp`）、**Devin**、**GitLab Duo**、**Kimi CLI**、**Qwen Code**、**OpenClaw** —— 以及其他兼容 **ACP（Agent Client Protocol）** 协议的代理

ConchTalk 会探测服务器上已安装的代理，因此上面只是代表性列举，并非完整清单。

## 数据流与隐私

ConchTalk 不运营用于接收、代理或同步应用数据的后端。网络请求只会由 App 直接发送至当前功能所需的目标服务。

| 数据 | 去向 |
|---|---|
| 服务器信息、聊天记录、记忆、设置与任务状态 | 存储在用户设备上 |
| SSH 密码、私钥与服务商 API Key | 存储在 iOS Keychain 中 |
| AI 提示词与相关上下文 | 用户配置的 AI endpoint。选择 Apple 私有云计算时发给 Apple；它不可用或达到每日限额时，如果配置了自有 endpoint，就发给该 endpoint |
| SSH 命令、文件与直连代理消息 | 用户配置的远程服务器 |
| 可选的联网搜索查询 | 用户选择的 Brave、Exa、AnySearch 或 Tavily 服务 |
| 从服务器主机解析得到的公网 IP | 第三方公开 Country API（`api.country.is`），用于获取两位国家代码 |

以上数据流均不经过 ConchTalk 账号、网关、中继或云同步服务。数据保留与第三方服务说明请参阅[隐私政策](./PRIVACY.md)。

## 可以做什么

- 使用密码或 SSH key 连接远程服务器
- 首次连接时确认服务器的 SHA256 主机密钥；密钥变化时对照新旧指纹，并可在设置中查看或删除已信任的主机密钥
- 通过 AI 规划多步任务并调用工具执行
- 在聊天里看到每一步：每次工具调用都显示目的、实际的命令或路径、结束方式（退出码、超时、未批准、连接中断等）和耗时。执行中的步骤显示已用时间和实时输出，排队和等待批准的步骤也会列出；失败的步骤直接显示输出末尾，修改文件显示改动对比。点开步骤可以查看和复制完整的命令与输出
- 把成功对话保存为操作手册。手册以 Skill 形式交给助手，也可在服务器列表或当前聊天中再次运行；Siri / 快捷指令通过「运行操作手册」意图指定手册和服务器名称。审批仍走原来的单服务器确认流程
- 对一个分组里的全部服务器跑同一条任务。并行上限与 subagent 相同，每台服务器仍然单独审批，结束后给出逐台对比
- 将独立子任务分派给专业 subagent 并行执行，减少主对话上下文噪音
- 在远程系统上读取、写入、编辑、搜索、上传文件
- 在应用内用 SFTP 浏览远端目录，预览文本和图片，下载文件，或把文件附加到当前聊天
- 可使用用户自己的搜索服务 API Key，通过 Brave、Exa、AnySearch 或 Tavily 搜索实时互联网内容
- 借助远程机器的网络抓取网页内容
- 优先通过 tmux 管理长时间运行任务
- 定时检查磁盘、负载和可选的服务状态。真正的时间由 iOS 后台刷新决定：大约不会短于 15 分钟，每次唤醒只查一台，系统也可能推迟或跳过
- 在检测到更合适的远程代理时建议切换到直连模式
- 跨对话记住每台服务器：可以让助手记住、更正或忘掉某件事，清理上下文时也会自动挑出长期有用的内容（端口、路径、决定、你的偏好）。见[记忆](#记忆)
- 多步任务实时显示计划清单（`update_plan`）；需要你做决定时以可点选项提问（`ask_user`）
- 离开 App 后任务继续运行：前台发起的任务交给 iOS 持续处理（`BGContinuedProcessingTask`，iOS 26+），系统界面显示进度并提供停止按钮
- 只读读取服务器上的 `~/AGENTS.md` 以及 `~/.agents/skills/*/SKILL.md` 的 name / description（每次连接读取一次），作为服务器参考上下文
- 长任务可以一直做下去：超长工具输出保留首尾，以前轮次的结果只在新一轮开始时缩短（对 prompt cache 友好）。空间不够时，把较早的对话换成一份交接说明，保留目标、你的限制、改过什么、查到什么和下一步，你的下一条消息也从它接着；写不成说明时才缩短较早的输出，最后才删掉；光是最近的输出就超出模型窗口时，也会缩短它们。上下文预算自动限制在「模型上下文窗口 − 回复预算」以内
- 中断后能接着做：命令执行途中断线时，会告诉模型「可能执行了，也可能没有」，让它先查服务器现状再决定，不会直接重跑；AI 请求失败会间隔重试；你停止任务或请求出错时，已经执行的步骤都会保留
- 同一次模型响应中连续的只读工具调用并行执行（最多 4 个）；写操作、审批与特殊工具保持串行且顺序不变
- 为每台服务器设置命令允许/拒绝列表，并在同一页撤销已保存的「始终允许」规则

### AI 设置

- **服务来源**（iOS 27 或更高版本）：自定义端点，或 *Apple 私有云计算*（Apple 的服务器模型）。后者不需要 API key，Apple 对每人每天的用量有限额。它不可用或达到限额时，如果配置了自定义端点，ConchTalk 会改用该端点。下面的设置中只有「思考力度」对它有效。
- **API 格式**：按服务商提供的接口选择。
  - *OpenAI Compatible*（Chat Completions）：适用于大多数服务商和本地模型服务。OpenAI 提示某个模型只能在 Responses 接口里调用工具时，ConchTalk 会自动改用该接口。
  - *OpenAI Responses*：OpenAI 的新接口，DeepSeek、xAI、OpenRouter 等也提供。对话不保存在服务商那里（`store: false`）。
  - *Anthropic*（Messages）：用于 Claude 模型。
  - *Google Gemini*（generateContent）：用于 Gemini 模型，适用于 Gemini API（`https://generativelanguage.googleapis.com/v1beta`），以及使用 API key 的 Vertex AI（`https://aiplatform.googleapis.com/v1/publishers/google`）。
- **最大输出**（仅 Anthropic）：回复 token 预算（`max_tokens`）。如果回复在工具调用中途被截断，ConchTalk 会告知模型，而不是执行不完整的调用。
- **思考力度**：模型思考 / 推理的力度。按各接口的要求，在工具调用之间把模型的推理内容原样带回（带签名的思考块、加密的推理内容、思考签名）。
- **最大上下文**：Claude 模型会在设置页脚显示其上下文窗口（200K 或 1M），超出部分自动截断。

## 内置工具

核心工具包括：

- `execute_ssh_command`（`timeout` 1–600 秒，默认 30；`background: true` 让命令脱离会话并写日志）
- `poll_background_command`（查看后台命令的日志、是否还在执行和退出码，可以最多等 120 秒直到它结束）
- `read_file`
- `write_file`
- `edit_file`
- `find_files`
- `grep_files`
- `upload_file`
- `web_search`（仅在设置中开启并保存所选搜索服务的 API Key 后可用）
- `web_fetch`
- `suggest_agent_connection`
- `activate_skill`
- `dispatch_subagent`
- `update_plan`（在对话中以清单展示代理的计划，无需审批）
- `ask_user`（向你提一个问题，可附最多 6 个选项，并结束本轮直到你回复）
- `memory_write`（按你的要求记住、更正或忘掉关于这台服务器的一件事，除 strict 模式外无需审批，聊天里能看到这一步）

## 记忆

每台服务器有一份带日期的简短事实清单，例如某个服务在哪里运行、做过什么决定和原因、你提过的限制。每次与这台服务器有关的请求都会带上它，所以用哪种语言提问都能对上，不需要先去查找。放不下时（约 2,000 token），优先带上你要求记住的和最新的。

- **按要求记**：直接说「记住……」「已经改成……了」「忘掉……」。自动整理不会改动或删除这些内容，放不下时也优先带上。
- **自动记**：清理上下文，或长对话被压缩时，会把这段对话再发给你的 AI 服务商一次，挑出值得留下的内容，并替换过时的旧内容。很多时候没有需要记的。命令输出本身不参与这一步，因为里面可能是别人写的文字；不过助手的回答和压缩时写的摘要可能引用它。
- **由你掌控**：在聊天的书本菜单里，或在服务器列表里长按一台服务器，打开「助手记忆」，可以查看全部内容，删除一条或全部，也可以为所有服务器关掉自动记。你删掉的内容，不会再从同一段对话里被记回来。
- **限制**：内容保存在本机，只会随着发给你所配置的 AI 服务商的请求离开设备。ConchTalk 能识别出来的密码、密钥和令牌不会保存。记忆不等于授权，审批照常进行。

## Subagents

主 agent 可以通过 `dispatch_subagent` 工具把聚焦子任务分派给 subagent。subagent 的中间探索不会污染主对话，只把整理后的结论回填给主 agent，从而节省上下文并降低噪音。

- **预置角色**：`explorer`（只读远程文件系统与系统环境探查）、`ops-diagnostician`（只读远程诊断）以及兜底的 `general-purpose`
- **并行执行**：互相独立的子任务可在并发上限内同时运行
- **权限继承**：subagent 继承父任务的权限级别，并以父工具表为基础按角色白名单裁剪；始终移除 `dispatch_subagent`（防止嵌套分派）以及仅限主 agent 使用的 `update_plan`、`ask_user`、`memory_write`
- **确认串行冒泡**：并行 subagent 若触发确认请求，会逐个进入同一套审批 UI
- **上下文隔离**：主对话只看到每个 subagent 的最终结论卡片

角色定义使用带 YAML frontmatter 的 Markdown 文件，放在 `Subagents/` 目录下，机制与 Skill 系统类似。

## 安全模型

每个工具都会声明安全级别，ConchTalk 再叠加全局权限策略：

- **safe**：可自动执行
- **needsConfirmation**：需要用户确认
- **forbidden**：禁止执行

权限模式：

- `strict`：即使是安全操作也需要确认
- `standard`：读操作自动执行，写操作确认，高危操作拦截
- `permissive`：读写操作可自动执行，但 `forbidden` 操作仍会被禁止

主机密钥不会在首次连接时静默信任。第一次连上时会显示 SHA256 指纹，确认后才保存；密钥变化时会并排显示旧指纹和新指纹，可以保留旧密钥或重置。已信任的主机密钥可在设置里查看和删除。

每台服务器可以有自己的命令允许列表和拒绝列表。拒绝列表优先：命中后即使命令本来可以自动执行，或已经被「始终允许」记住，也不会执行。自定义允许只对未被内置规则判定为禁止的命令生效。同一页可以查看并撤销已保存的「始终允许」规则。

额外安全约束：`web_search` 由 App 使用 Keychain 中的用户 Key 直接请求所选的 Brave、Exa、AnySearch 或 Tavily 服务；关闭或未配置 Key 时，不会向模型暴露该工具。

并行工具调用：只有安全闸门本来就会自动执行的调用（白名单只读工具且参数判定为 `safe`）才会并发执行；遇到写操作、需要审批的调用或其他工具时并行批次立即结束，其后的调用不会在你审批前执行。`strict` 模式下从不并行。服务器的 `~/AGENTS.md` 与 skills 摘要和其他服务器数据一样，作为不可信参考数据传给模型，不能授予权限或绕过审批。

## 架构概览

ConchTalk 采用 **SwiftUI + MVVM + Clean Architecture**。

```text
Sources/
├── App/                    # 应用装配与生命周期
├── Data/
│   ├── ACP/                # 直连代理传输与会话管理
│   ├── BackgroundTask/     # 任务编排（门面 + Coordinator 模式）
│   ├── Chat/               # ChatMessageRepository 等聊天数据层
│   ├── Context/            # Token 预算与上下文压缩
│   ├── Memory/             # 每台服务器的事实：保存、从对话里整理、放进提示词
│   ├── Network/            # AI 客户端：用户自有 API 与接口协议适配、Apple 私有云计算
│   ├── Persistence/        # SwiftData 模型与存储
│   ├── Security/           # Keychain
│   ├── Settings/           # 本地设置
│   ├── Skills/             # Markdown Skill 解析与注册
│   ├── Speech/             # 语音识别与音频权限管理
│   ├── SSH/                # SSH 连接、exec channel、密钥处理
│   └── Tools/              # AI 工具实现
├── Domain/                 # 实体、协议、用例
├── Presentation/           # SwiftUI 页面与 ViewModel
└── Resources/Skills/       # 内置 Skill 模板
```

主要运行路径包括：

- **聊天会话协调**：`ChatSessionCoordinator` 作为聊天会话的单一状态源；直连模式由 `DirectSessionCoordinator` 管理
- **AI 请求**：`RoutingAIService` 按设置把请求交给所选的服务。`UserAIService` 读取用户保存的 endpoint、API key、model 和 API 格式后直接请求该服务商；`PCCAIService`（iOS 27+）通过 Foundation Models 框架请求 Apple 私有云计算。私有云计算不可用、连不上或达到用量限制时，如果配置了自有 endpoint，就改用它；没有配置时，暂时的故障会间隔重试。已经显示了一部分才断开时，先向私有云计算重新请求。不存在平台 token、账户权限、托管 endpoint 或兜底网关
- **AI agent loop**：由 `ExecuteNaturalLanguageCommandUseCase` 驱动，按”模型回复 → 工具调用 → 工具结果 → 下一轮模型回复”的方式循环推进
- **Subagent 编排**：`dispatch_subagent` 在 agent loop 中被拦截并交给 `SubagentRunner` 执行；角色定义来自 `Subagents/`，执行时受并发上限、受限工具表（禁止嵌套分派）和 `SubagentApprovalGate` 串行确认保护
- **工具执行路径**：工具调用先经过 `ToolSafetyGate` 校验，再由支持流式的 `StreamingToolExecutor` 执行
- **聊天里的步骤**：agent loop 发出 `ToolStepEvent`，更新 `TaskStreamingStateStore` 里进行中的 `ActiveToolStep`；结束的调用连同 `ToolOutcome` 一起保存。直连代理的工具调用统一成 `AgentToolStep`，保存为同样的消息，两者共用 `ToolStepView` 显示
- **SSH 执行**：远程命令通过隔离的 exec channel 执行，而不是依赖共享的持久 shell 状态
- **后台任务管理**：`TaskExecutionCoordinator` 编排任务排队、执行、审批续体和善后处理；`PerServerTaskQueue` 按服务器维度管理 FIFO 队列；`LiveActivityManager` 通过 Live Activity 延长后台运行时间
- **直连代理模式**：`DirectAgentSession` 会根据代理类型路由到 Claude Code、Codex 或 ACP 代理连接实现。Grok Build 在新建会话前先用服务器上已有的登录信息登录；代理要求的登录 App 办不到时，连接失败并写明登录方法。每个代理启动时会报告自己的进程号和启动时间，退出直连时只结束这个进程和它启动的进程，不影响用户在同一台服务器上自己运行的代理

## 平台与技术栈

- **语言：** Swift
- **UI：** SwiftUI
- **持久化：** SwiftData
- **SSH：** Citadel / SwiftNIO SSH
- **目标平台：** iOS 26+

## 直接依赖

ConchTalk 当前声明的直接 Swift Package 依赖如下：

| Package | 用途 | License | 仓库 |
|---|---|---|---|
| Citadel | SSH 客户端能力与相关 SSH 基础功能（临时 vendored 于 `Vendor/`，并附带修复 GHSA-998x-vgvp-xwpc 的 swift-nio-ssh 补丁，见 `Vendor/README.md`） | MIT | https://github.com/orlandos-nl/citadel |
| swift-acp (`ACPModel`) | 用于直连代理能力中的 ACP 协议模型集成 | MIT | https://github.com/wiedymi/swift-acp |

## 第三方资源与数据来源

- **AI Agent 头像资源** 基于 **Lobe Icons**  
  仓库：https://github.com/lobehub/lobe-icons  
  License：MIT

- **IP 国家检测** 强制通过 HTTPS 调用第三方公开的 **Country API**，应用不再内置本地 IP 数据库，也不提供离线回退
  - 服务：https://country.is/ · 仓库：https://github.com/lineofflight/country
  - 隐私说明：应用会将服务器主机解析得到的公网 IP 地址发送至 `api.country.is`，仅查询两位国家代码
  
详见 [THIRD_PARTY_NOTICES.md](./THIRD_PARTY_NOTICES.md)。

## 鸣谢

特别感谢 [LINUX.DO](https://linux.do) 提供推广平台。

## 项目许可证

本项目使用 **Apache License 2.0** 开源。详见 [LICENSE](./LICENSE)。

版权所有 © 2026 REVU Limited Liability Company
