/// 文件说明：AgentLogoProviderTests，测试品牌 Logo 提供逻辑。
import Testing
import SwiftUI
@testable import ConchTalk

@Suite("AgentLogoProvider")
struct AgentLogoProviderTests {

    @Test("logo(for:) 对每个 AgentType 不 crash")
    func logoForAllAgentTypes() {
        for agentType in AgentType.allCases {
            let _ = AgentLogoProvider.logo(for: agentType)
        }
    }

    @Test("每个 AgentType 都有 logo asset，没有的有系统图标")
    func logoAssetsExistInBundle() {
        for agentType in AgentType.allCases {
            if let asset = agentType.logoAssetName {
                #expect(UIImage(named: asset) != nil, "Missing logo asset for \(agentType): \(asset)")
            } else {
                #expect(agentType.systemIcon.flatMap { UIImage(systemName: $0) } != nil, "Missing symbol for \(agentType)")
            }
        }
    }
}
