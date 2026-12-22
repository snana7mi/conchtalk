/// 文件说明：HostKeyPrompting，主机密钥确认的抽象，让连接可以等用户看完指纹。
import Foundation

/// HostKeyPrompting：
/// 首次连接或密钥变化时，由界面实现这个协议并挂起连接流程，直到用户接受或拒绝。
/// 等待期间不持有 SSH 连接，用户可以慢慢核对，不受登录超时影响。
/// 接受之后才允许存储层做原子写入。
nonisolated protocol HostKeyPrompting: Sendable {
    func decide(_ prompt: HostKeyPrompt) async -> HostKeyPromptDecision
}
