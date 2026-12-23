/// 文件说明：HostKeyPromptCenterTests，验证指纹确认能从后台执行器安全发起，并逐条展示。
import Foundation
import Testing
@testable import ConchTalk

@Suite("HostKeyPromptCenter", .timeLimit(.minutes(1)))
struct HostKeyPromptCenterTests {
    private let center = HostKeyPromptCenter()
    private let first = HostKeyPrompt(id: UUID(), host: "a.example", port: 22, admission: .firstUse(fingerprint: "aa"))
    private let second = HostKeyPrompt(id: UUID(), host: "b.example", port: 22, admission: .firstUse(fingerprint: "bb"))

    @Test("从后台执行器发起确认不会崩溃（issue #11）")
    func decideFromBackgroundExecutor() async throws {
        let decision = decideInBackground(first)
        try await waitUntilPending(first)
        center.answer(.accept, for: first.id)
        #expect(await decision.value == .accept)
        #expect(center.pending == nil)
    }

    @Test("两台服务器依次确认，上一张确认页晚到的关闭回调不影响下一台")
    func promptsAreShownOneAtATime() async throws {
        let firstDecision = decideInBackground(first)
        try await waitUntilPending(first)
        let secondDecision = decideInBackground(second)
        center.answer(.accept, for: first.id)
        #expect(await firstDecision.value == .accept)
        try await waitUntilPending(second)

        center.answer(.reject, for: first.id)
        #expect(center.pending == second)

        center.answer(.accept, for: second.id)
        #expect(await secondDecision.value == .accept)
    }

    @Test("取消连接时撤下它自己的确认，并轮到下一台")
    func cancellingWithdrawsOnlyItsOwnPrompt() async throws {
        let firstDecision = decideInBackground(first)
        try await waitUntilPending(first)
        let secondDecision = decideInBackground(second)
        firstDecision.cancel()
        #expect(await firstDecision.value == .reject)
        try await waitUntilPending(second)

        secondDecision.cancel()
        #expect(await secondDecision.value == .reject)
        #expect(center.pending == nil)
    }

    @Test("rejectAll 同时结束当前和排队中的确认")
    func rejectAllResolvesEverything() async throws {
        let firstDecision = decideInBackground(first)
        try await waitUntilPending(first)
        // 在 MainActor 上发起并让出一次，保证 rejectAll 之前它已经进入队列
        let secondDecision = Task { await center.decide(second) }
        await Task.yield()
        center.rejectAll()
        #expect(await firstDecision.value == .reject)
        #expect(await secondDecision.value == .reject)
        #expect(center.pending == nil)
    }

    /// SSH 连接跑在协作线程池上。从 MainActor 直接调用会掩盖隔离错误，所以必须用 detached。
    private func decideInBackground(_ prompt: HostKeyPrompt) -> Task<HostKeyPromptDecision, Never> {
        let prompter: any HostKeyPrompting = center
        return Task.detached { await prompter.decide(prompt) }
    }

    private func waitUntilPending(_ prompt: HostKeyPrompt) async throws {
        while center.pending != prompt {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
