/// 文件说明：StrategyMemory，记住端点不接受的请求写法。
import Foundation
import os

/// StrategyMemory：
/// 端点拒绝过某种写法、换了一种才成功之后，同样配置的请求直接用换过的写法，不用每一步都先失败一次。
/// 只保存在内存里，重新打开 App 后会再试。
nonisolated final class StrategyMemory: Sendable {
    /// 后台请求和对话分开记：它们发送的参数不同，不接受其中一种不代表不接受另一种。
    private struct Key: Hashable {
        let source: ProviderReplay.Source
        let strategy: AnyHashable
        let isStreaming: Bool

        init(_ config: AIRequestConfig, isStreaming: Bool) {
            source = config.replaySource
            strategy = AnyHashable(config.strategy)
            self.isStreaming = isStreaming
        }
    }

    private let known = OSAllocatedUnfairLock<[Key: any APIFormatStrategy]>(uncheckedState: [:])

    /// 这个配置之前成功过的写法；没有换过时就是原来的。
    func strategy(for config: AIRequestConfig, isStreaming: Bool) -> any APIFormatStrategy {
        known.withLockUnchecked { $0[Key(config, isStreaming: isStreaming)] } ?? config.strategy
    }

    /// 记下 `config` 换成 `strategy` 之后成功了。
    func remember(_ strategy: any APIFormatStrategy, for config: AIRequestConfig, isStreaming: Bool) {
        known.withLockUnchecked { $0[Key(config, isStreaming: isStreaming)] = strategy }
    }
}
