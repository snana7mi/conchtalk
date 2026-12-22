/// 文件说明：HostKeyPromptCenter，把 SSH 连接需要的指纹确认挂到界面上。
import SwiftUI

/// HostKeyPromptCenter：
/// 主线程上一次只展示一条确认。下一条排队，避免两台服务器同时连时互相覆盖。
@MainActor
@Observable
final class HostKeyPromptCenter: HostKeyPrompting {
    private(set) var pending: HostKeyPrompt?
    private var waiter: CheckedContinuation<HostKeyPromptDecision, Never>?
    private var queue: [(HostKeyPrompt, CheckedContinuation<HostKeyPromptDecision, Never>)] = []

    /// 必须在方法上显式写 `@MainActor`：`HostKeyPrompting` 是 nonisolated 协议，
    /// 编译器会让实现方法沿用协议的隔离，而不是类上的 `@MainActor`。
    /// 漏掉它，方法会跑在调用方的执行器上，SSH 连接用的是协作线程池。
    @MainActor
    func decide(_ prompt: HostKeyPrompt) async -> HostKeyPromptDecision {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if waiter == nil {
                    pending = prompt
                    waiter = continuation
                } else {
                    queue.append((prompt, continuation))
                }
            }
        } onCancel: {
            Task { @MainActor in self.withdraw(prompt.id) }
        }
    }

    /// 用户在确认页做出选择。`id` 不是当前这条时忽略：
    /// 上一张确认页收起的回调可能晚到，不能替用户拒绝下一台服务器。
    func answer(_ decision: HostKeyPromptDecision, for id: HostKeyPrompt.ID) {
        guard let waiter, pending?.id == id else { return }
        self.waiter = nil
        pending = nil
        waiter.resume(returning: decision)
        promote()
    }

    /// 连接被取消时拒绝当前和排队中的全部确认，让连接流程能够结束。
    func rejectAll() {
        let current = waiter
        waiter = nil
        pending = nil
        current?.resume(returning: .reject)
        let queued = queue
        queue.removeAll()
        for item in queued {
            item.1.resume(returning: .reject)
        }
    }

    /// 发起连接的任务已取消：撤下它自己的确认，不影响排队中的其他服务器。
    private func withdraw(_ id: HostKeyPrompt.ID) {
        if pending?.id == id {
            answer(.reject, for: id)
        } else if let index = queue.firstIndex(where: { $0.0.id == id }) {
            queue.remove(at: index).1.resume(returning: .reject)
        }
    }

    private func promote() {
        guard !queue.isEmpty else { return }
        let next = queue.removeFirst()
        pending = next.0
        waiter = next.1
    }
}
