/// 文件说明：ToolResultContextPolicy，决定工具输出以多长的形式留在模型上下文里。
import Foundation

/// ToolResultContextPolicy：
/// 1. 单条输出超过上限时保留头尾（错误信息和汇总通常在结尾）。
/// 2. 新一轮开始时，把很久以前的结果缩短一次（`settled`）。
/// 3. 运行途中只有空间不够、又写不成交接说明时才再缩短（`clearingOldOutputs`），平时不改已经发过的内容。
/// 4. 模型仍然说太长时，最近的结果也逐步缩短（`halvingLongestOutputs`）。
nonisolated enum ToolResultContextPolicy {
    /// 单条工具输出发给模型的字符上限。
    static let maxToolOutputChars = 32_000
    /// 头尾截断时开头所占比例。
    static let headShare = 0.6
    /// 始终完整保留的最近工具结果条数。
    static let keepRecentResults = 8
    /// 清理边界每次推进的条数，相邻几轮之间更早的内容因此保持不变。
    static let clearingBatch = 4
    /// 小于此字符数的旧输出不清理。
    static let clearableMinChars = 2_000
    /// 清理后保留的开头 / 结尾字符数。
    static let clearedHeadChars = 300
    static let clearedTailChars = 200
    /// 失败和成功的结果各保留多少轮，超过后只留一行。
    static let failedResultTurns = 3
    static let succeededResultTurns = 5
    /// 没有对应调用的拒绝提示保留多少轮。
    static let denialTurns = 2

    /// 超长文本保留头尾，中间以省略标记替换。
    static func headTail(_ text: String, limit: Int = maxToolOutputChars) -> String {
        guard text.count > limit, limit > 0 else { return text }
        let headCount = Int(Double(limit) * headShare)
        let tailCount = limit - headCount
        let omitted = text.count - headCount - tailCount
        return String(text.prefix(headCount))
            + "\n\n… [\(omitted) characters omitted from the middle of this output] …\n\n"
            + String(text.suffix(tailCount))
    }

    /// 旧工具输出缩短后的样子。
    static func clearedStub(toolName: String, output: String) -> String {
        let head = String(output.prefix(clearedHeadChars))
        let tail = String(output.suffix(clearedTailChars))
        return "[Older \(toolName) output shortened to save space: \(output.count) characters, only the start and end are kept. If you need the rest, look it up again; never guess it.]\n"
            + head + "\n…\n" + tail
    }

    /// 按工具结果在会话中的顺序（旧 → 新）返回需要清理的下标。
    /// - Parameter sizes: 每条工具结果的字符数。
    static func clearedIndices(sizes: [Int]) -> Set<Int> {
        let eligible = sizes.count - keepRecentResults
        guard eligible > 0 else { return [] }
        let boundary = (eligible / clearingBatch) * clearingBatch
        guard boundary > 0 else { return [] }
        return Set((0..<boundary).filter { sizes[$0] >= clearableMinChars })
    }

    // MARK: - 用在整段历史上

    /// 新一轮开始时调用一次：定下每条旧结果发给模型的内容，这一轮里不再改动。
    /// `history` 不含用户刚发的这条消息。
    static func settled(_ history: [Message]) -> [Message] {
        let turnsAgo = turnDistances(in: history)
        let kept = zip(history, turnsAgo).filter { message, turns in
            // 旧版本的拒绝提示没有带上调用，过几轮就没有参考价值了
            !(message.systemMessageType == .commandDenied && message.toolCall == nil && turns > denialTurns)
        }
        let texts = kept.map { message, _ in message.toolCall == nil ? "" : ToolResultText.text(for: message) }
        let results = kept.indices.filter { kept[$0].0.toolCall != nil && !kept[$0].0.isLoading }
        let cleared = clearedIndices(sizes: results.map { texts[$0].count })

        var settled = kept.map(\.0)
        for (order, index) in results.enumerated() {
            guard let call = settled[index].toolCall else { continue }
            let text = texts[index]
            let failed = isFailure(settled[index])
            settled[index].resultForModel = if failed && kept[index].1 > failedResultTurns {
                failureStub(settled[index], call)
            } else if !failed && kept[index].1 > succeededResultTurns {
                "[Earlier \(call.toolName) call succeeded; output omitted.]"
            } else if cleared.contains(order) {
                clearedStub(toolName: call.toolName, output: text)
            } else {
                text
            }
        }
        return settled
    }

    /// 空间不够时调用：缩短最近几条以外的大段结果。没有可以缩短的就返回 nil。
    static func clearingOldOutputs(in history: [Message]) -> [Message]? {
        let results = history.indices.filter { history[$0].toolCall != nil }
        var cleared = history
        var changed = false
        for index in results.dropLast(keepRecentResults) {
            guard let call = history[index].toolCall else { continue }
            let text = ToolResultText.text(for: history[index])
            guard text.count >= clearableMinChars else { continue }
            cleared[index].resultForModel = clearedStub(toolName: call.toolName, output: text)
            changed = true
        }
        return changed ? cleared.map(markingThinkingStale) : nil
    }

    /// 最近的结果也太长时调用：最长的那些各留一半，头尾都在。没有大段结果可以缩短就返回 nil。
    static func halvingLongestOutputs(in history: [Message]) -> [Message]? {
        let texts = history.map { $0.toolCall == nil ? "" : ToolResultText.text(for: $0) }
        let limit = (texts.map(\.count).max() ?? 0) / 2
        guard limit >= clearableMinChars else { return nil }
        var halved = history
        for index in history.indices where texts[index].count > limit {
            halved[index].resultForModel = headTail(texts[index], limit: limit)
        }
        return halved.map(markingThinkingStale)
    }

    /// 前面的内容改过以后，Claude 的思考块不能再原样发回。
    static func markingThinkingStale(_ message: Message) -> Message {
        var marked = message
        marked.hasStaleThinking = true
        return marked
    }

    /// 每条消息离现在隔了几轮：最近结束的那一轮是 1。
    private static func turnDistances(in history: [Message]) -> [Int] {
        var turns = 1
        return history.reversed().map { message in
            defer { if message.role == .user { turns += 1 } }
            return turns
        }.reversed()
    }

    private static func isFailure(_ message: Message) -> Bool {
        if let outcome = message.toolCall?.outcome { return outcome.isFailure }
        // 旧版本没有保存结束方式，只能从消息类型和输出里判断
        if message.systemMessageType == .commandDenied { return true }
        let output = (message.toolOutput ?? "").lowercased()
        return ["error:", "failed:", "command not found", "no such file", "permission denied", "connection refused", "blocked:"]
            .contains { output.contains($0) }
    }

    /// 失败的旧结果只留退出码和第一行输出。
    private static func failureStub(_ message: Message, _ call: ToolCall) -> String {
        var output = message.toolOutput ?? ""
        if output.isEmpty, message.systemMessageType == .commandDenied { output = ToolResultText.denied }
        let firstLine = output.prefix { $0 != "\n" }.prefix(300)
        let details = [call.outcome.flatMap(ToolResultText.summary), String(firstLine)].compactMap { $0 }.filter { !$0.isEmpty }
        return "[Earlier \(call.toolName) call failed; output omitted.] " + details.joined(separator: ": ")
    }
}
