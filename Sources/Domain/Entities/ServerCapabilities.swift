/// 文件说明：ServerCapabilities，描述远端服务器探测到的可用工具与特性。
import Foundation

/// ServerCapabilities：
/// 在 SSH 连接建立后通过探测命令检测远端服务器的工具可用性，
/// 供长时间任务管理等功能选择最优执行策略。
nonisolated struct ServerCapabilities: Sendable {
    /// 远端可用的编码代理列表。
    var availableAgents: [AgentInfo] = []
    /// 代理探测是否已完成。未完成时不应据此过滤工具定义。
    var agentDetectionCompleted: Bool = false

    /// 未探测时的默认值（保守策略：均不可用，但不过滤工具）。
    static let unknown = ServerCapabilities()
}

/// AgentInfo：远端服务器上可用的编码代理信息。
nonisolated struct AgentInfo: Sendable, Codable, Hashable {
    let type: AgentType
    let path: String
    let version: String?
    /// 需要外部包装器的代理使用此字段覆盖默认 acpCommand。
    let wrapperCommand: String?

    init(type: AgentType, path: String, version: String?, wrapperCommand: String? = nil) {
        self.type = type
        self.path = path
        self.version = version
        self.wrapperCommand = wrapperCommand
    }

    /// 构造启动代理的 ACP 命令。
    /// - wrapperCommand 非空时优先使用。
    /// - openclaw 的 ACP 模式是 Gateway 桥接器，需要 `--session` 指定已有的 Gateway session key，
    ///   否则自动生成的 `acp:<uuid>` key 缺少 ACP 元数据导致 ACP_SESSION_INIT_FAILED。
    var acpCommand: String {
        if let wrapperCommand {
            return wrapperCommand
        }
        switch type {
        case .openclaw:
            return "\(path) \(type.acpFlag) --session agent:main:main --reset-session"
        case .vtcode:
            // 它的 ACP 默认关闭，不打开就直接退出
            return "env VT_ACP_ENABLED=1 VT_ACP_ZED_ENABLED=1 \(path) \(type.acpFlag)"
        default:
            return type.acpFlag.isEmpty ? path : "\(path) \(type.acpFlag)"
        }
    }
}

/// AgentType：支持的编码代理类型。原始值就是服务器上的程序名，探测、启动和告诉 AI 时都用它。
///
/// 新增代理只需：
/// 1. 添加 case
/// 2. 在 metadataTable 中添加一行
/// 3. 在 Theme.directMode(for:) 中补充颜色
/// CaseIterable 自动将新 case 纳入探测和 UI 展示。
nonisolated enum AgentType: String, Sendable, Codable, Hashable, CaseIterable {
    case opencode
    case gemini
    case kimi
    case openclaw
    case qwen
    case claude
    case codex
    // ACP 原生支持的代理
    case cline
    case goose
    case junie
    case openhands
    case auggie
    case autodev
    case blackbox
    case devin
    case droid
    case duo
    case fount
    case grok
    case kilo
    case mcode
    case qodercli
    case stakpak
    case vtcode
    case agentpool
    case codebuddy
    // 程序名和 case 名不同的代理
    case cursor = "cursor-agent"
    case githubCopilot = "copilot"
    case dockerAgent = "docker-agent"
    case antigravity = "agy"
    case kiroCli = "kiro-cli"
    // Amp 和 Mistral 另有一个只说 ACP 的程序，不带参数
    case amp = "amp-acp"
    case vibe = "vibe-acp"
    case codeAssistant = "code-assistant"
    case fastAgentAcp = "fast-agent-acp"

    // MARK: - 元数据

    /// AgentTypeMetadata：每个 AgentType 的静态属性集合，避免多个 computed property 各自 switch。
    private struct Metadata {
        let isCodingAgent: Bool
        let acpFlag: String
        let displayName: String
        let systemIcon: String?
        let iconEmoji: String?
        let logoAssetName: String?
        /// 在服务器上登录它的命令。只填官方文档写明的。
        var signInCommand: String?
    }

    /// 所有 AgentType 的元数据查表。新增 case 时只需在此处添加一行。
    private static let metadataTable: [AgentType: Metadata] = [
        // 现有代理
        .opencode:      Metadata(isCodingAgent: true,  acpFlag: "acp",   displayName: "OpenCode",        systemIcon: "chevron.left.forwardslash.chevron.right", iconEmoji: nil,    logoAssetName: "logo-opencode"),
        .gemini:        Metadata(isCodingAgent: true,  acpFlag: "--acp", displayName: "Gemini CLI",       systemIcon: "sparkles",                iconEmoji: nil,    logoAssetName: "logo-gemini"),
        .kimi:          Metadata(isCodingAgent: true,  acpFlag: "acp",   displayName: "Kimi CLI",         systemIcon: "moon.stars",              iconEmoji: nil,    logoAssetName: "logo-kimi"),
        .openclaw:      Metadata(isCodingAgent: false, acpFlag: "acp",   displayName: "OpenClaw",         systemIcon: nil,                       iconEmoji: "🦞",  logoAssetName: "logo-openclaw"),
        .qwen:          Metadata(isCodingAgent: true,  acpFlag: "--acp", displayName: "Qwen Code",        systemIcon: "questionmark.bubble",      iconEmoji: nil,    logoAssetName: "logo-qwen"),
        .claude:        Metadata(isCodingAgent: true,  acpFlag: "",      displayName: "Claude Code",      systemIcon: "brain",                   iconEmoji: nil,    logoAssetName: "logo-claude"),
        .codex:         Metadata(isCodingAgent: true,  acpFlag: "",      displayName: "Codex",            systemIcon: "cube",                    iconEmoji: nil,    logoAssetName: "logo-codex"),
        // ACP 原生支持的代理
        .cline:         Metadata(isCodingAgent: true,  acpFlag: "--acp", displayName: "Cline",            systemIcon: "eye",                     iconEmoji: nil,    logoAssetName: "logo-cline"),
        .cursor:        Metadata(isCodingAgent: true,  acpFlag: "acp",   displayName: "Cursor",           systemIcon: "cursorarrow.rays",        iconEmoji: nil,    logoAssetName: "logo-cursor"),
        .githubCopilot: Metadata(isCodingAgent: true,  acpFlag: "--acp", displayName: "GitHub Copilot",   systemIcon: "airplane",                iconEmoji: nil,    logoAssetName: "logo-github-copilot"),
        .goose:         Metadata(isCodingAgent: true,  acpFlag: "acp",   displayName: "Goose",            systemIcon: "bird",                    iconEmoji: nil,    logoAssetName: "logo-goose"),
        .junie:         Metadata(isCodingAgent: true,  acpFlag: "--acp=true", displayName: "Junie",       systemIcon: "hammer",                  iconEmoji: nil,    logoAssetName: "logo-junie"),
        .kiroCli:       Metadata(isCodingAgent: true,  acpFlag: "acp",   displayName: "Kiro CLI",         systemIcon: "bolt.circle",             iconEmoji: nil,    logoAssetName: "logo-kiro"),
        .openhands:     Metadata(isCodingAgent: true,  acpFlag: "acp",   displayName: "OpenHands",        systemIcon: "hand.raised",             iconEmoji: nil,    logoAssetName: "logo-openhands"),
        .auggie:        Metadata(isCodingAgent: true,  acpFlag: "--acp", displayName: "Augment Code",     systemIcon: "plus.magnifyingglass",    iconEmoji: nil,    logoAssetName: "logo-augment"),
        .autodev:       Metadata(isCodingAgent: true,  acpFlag: "--acp", displayName: "AutoDev",          systemIcon: "gearshape.2",             iconEmoji: nil,    logoAssetName: "logo-autodev"),
        .blackbox:      Metadata(isCodingAgent: true,  acpFlag: "--experimental-acp", displayName: "Blackbox AI", systemIcon: "square.fill",    iconEmoji: nil,    logoAssetName: "logo-blackbox", signInCommand: "blackbox configure"),
        .codeAssistant: Metadata(isCodingAgent: true,  acpFlag: "acp",   displayName: "Code Assistant",   systemIcon: "person.badge.key",        iconEmoji: nil,    logoAssetName: "logo-code-assistant"),
        .dockerAgent:   Metadata(isCodingAgent: true,  acpFlag: "serve acp", displayName: "Docker Agent", systemIcon: "shippingbox",             iconEmoji: nil,    logoAssetName: "logo-cagent"),
        .fastAgentAcp:  Metadata(isCodingAgent: false, acpFlag: "",      displayName: "fast-agent",       systemIcon: "bolt",                    iconEmoji: nil,    logoAssetName: "logo-fast-agent"),
        .droid:         Metadata(isCodingAgent: true,  acpFlag: "exec --output-format acp", displayName: "Factory Droid", systemIcon: "cpu",  iconEmoji: nil,    logoAssetName: "logo-droid"),
        .fount:         Metadata(isCodingAgent: false, acpFlag: "acp",   displayName: "fount",            systemIcon: "drop",                    iconEmoji: nil,    logoAssetName: "logo-fount"),
        .mcode:         Metadata(isCodingAgent: true,  acpFlag: "acp",   displayName: "Minion Code",      systemIcon: "ant",                     iconEmoji: nil,    logoAssetName: "logo-mcode"),
        .vibe:          Metadata(isCodingAgent: true,  acpFlag: "",      displayName: "Mistral",          systemIcon: "waveform",                iconEmoji: nil,    logoAssetName: "logo-mistral-vibe"),
        .qodercli:      Metadata(isCodingAgent: true,  acpFlag: "--acp", displayName: "Qoder CLI",        systemIcon: "terminal",                iconEmoji: nil,    logoAssetName: "logo-qoder"),
        .stakpak:       Metadata(isCodingAgent: true,  acpFlag: "acp",   displayName: "Stakpak",          systemIcon: "server.rack",             iconEmoji: nil,    logoAssetName: "logo-stakpak"),
        .vtcode:        Metadata(isCodingAgent: true,  acpFlag: "acp",   displayName: "VT Code",          systemIcon: "text.cursor",             iconEmoji: nil,    logoAssetName: "logo-vtcode"),
        .agentpool:     Metadata(isCodingAgent: false, acpFlag: "serve-acp", displayName: "AgentPool",    systemIcon: "person.3",                iconEmoji: nil,    logoAssetName: "logo-agentpool"),
        .codebuddy:     Metadata(isCodingAgent: true,  acpFlag: "--acp",     displayName: "CodeBuddy",    systemIcon: "ladybug",                 iconEmoji: nil,    logoAssetName: "logo-codebuddy"),
        // 没有品牌 Logo，用系统图标代替
        .grok:          Metadata(isCodingAgent: true,  acpFlag: "--no-auto-update agent stdio", displayName: "Grok Build", systemIcon: "atom", iconEmoji: nil,   logoAssetName: nil, signInCommand: "grok login"),
        .antigravity:   Metadata(isCodingAgent: true,  acpFlag: "acp",   displayName: "Antigravity",      systemIcon: "arrow.up.circle",         iconEmoji: nil,    logoAssetName: nil, signInCommand: "agy"),
        .kilo:          Metadata(isCodingAgent: true,  acpFlag: "acp",   displayName: "Kilo Code",        systemIcon: "scalemass",               iconEmoji: nil,    logoAssetName: nil, signInCommand: "kilo auth login"),
        .amp:           Metadata(isCodingAgent: true,  acpFlag: "",      displayName: "Amp",              systemIcon: "amplifier",               iconEmoji: nil,    logoAssetName: nil, signInCommand: "amp login"),
        .devin:         Metadata(isCodingAgent: true,  acpFlag: "acp",   displayName: "Devin",            systemIcon: "circle.hexagongrid",      iconEmoji: nil,    logoAssetName: nil, signInCommand: "devin auth login"),
        .duo:           Metadata(isCodingAgent: true,  acpFlag: "acp",   displayName: "GitLab Duo",       systemIcon: "person.2",                iconEmoji: nil,    logoAssetName: nil, signInCommand: "glab auth login"),
    ]

    /// 获取当前 case 的元数据（metadataTable 覆盖了所有 case，不会 nil）。
    private var metadata: Metadata { Self.metadataTable[self]! }

    // MARK: - 探测相关

    /// 是否为编码代理（需要工作目录选择）。
    /// openclaw 不是编码代理，不需要工作目录选择。
    var isCodingAgent: Bool { metadata.isCodingAgent }

    /// 远端命令行二进制名（用于 `command -v` 探测）。
    var binaryName: String { rawValue }

    /// 启动 ACP 模式的子命令或 flag。为空时程序本身就是 ACP 服务。
    var acpFlag: String { metadata.acpFlag }

    /// 在服务器上登录它的命令，不确定时为 nil。
    var signInCommand: String? { metadata.signInCommand }

    // MARK: - UI 展示

    /// 用户可见的显示名。
    var displayName: String { metadata.displayName }

    /// SF Symbols 图标名（openclaw 无合适 SF Symbol，使用 emoji 替代）。
    var systemIcon: String? { metadata.systemIcon }

    /// Emoji 图标（仅 SF Symbols 无法覆盖的 agent 使用）。
    var iconEmoji: String? { metadata.iconEmoji }

    /// 品牌 Logo 在 xcassets 中的 image set 名称。没有 Logo 的用系统图标。
    var logoAssetName: String? { metadata.logoAssetName }

    /// 根据名字反查 AgentType：历史直连消息里代理自报的名字，或者 AI 建议连接时说的名字。
    /// 先找完全相同的，再找开头相同的，最后找包含的，免得短名字抢先对上别的代理。
    static func from(displayName: String) -> AgentType? {
        let input = normalizedAgentName(displayName)
        guard !input.isEmpty else { return nil }
        let candidates = allCases.map { type in
            (type: type, names: [type.displayName, type.rawValue].map(normalizedAgentName))
        }
        func first(where matches: (String) -> Bool) -> AgentType? {
            candidates.first { $0.names.contains(where: matches) }?.type
        }
        return first { $0 == input }
            ?? first { input.hasPrefix($0) }
            ?? first { input.count >= 3 && $0.hasPrefix(input) }
            // Amp、Duo 这样的短名字会碰巧出现在别的词里
            ?? first { $0.count >= 4 && input.contains($0) }
    }

    private static func normalizedAgentName(_ value: String) -> String {
        let scalars = value.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }
        return String(String.UnicodeScalarView(scalars))
    }

}
