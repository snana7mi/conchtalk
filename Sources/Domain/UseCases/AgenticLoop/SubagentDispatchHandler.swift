/// 文件说明：SubagentDispatchHandler，拦截 dispatch_subagent：解析任务、调用 Runner、汇总结论。
import Foundation

/// SubagentDispatchHandler：
/// 把 dispatch_subagent 的参数解析为 [SubagentTask]，调用 SubagentRunning，
/// 再把每个子 agent 的结论汇总成一条工具结果。消息的记录由主循环负责。
nonisolated enum SubagentDispatchHandler {

    /// DispatchOutput：一次分派的结果。
    struct DispatchOutput: Sendable {
        /// 全部任务的结论或失败原因。
        let output: String
        /// 至少有一个子 agent 完成了任务。
        let succeeded: Bool
    }

    /// 处理 dispatch_subagent 工具调用。
    /// - Parameters:
    ///   - toolCall: AI 发起的 dispatch_subagent 调用（参数含 tasks 数组）。
    ///   - runner: 子 agent 编排器，执行解析出的任务。
    static func handle(toolCall: ToolCall, runner: SubagentRunning) async -> DispatchOutput {
        let tasks = parseTasks(toolCall)
        guard !tasks.isEmpty else {
            return DispatchOutput(
                output: "ERROR: dispatch_subagent requires a non-empty 'tasks' array of { subagent_type, prompt }.",
                succeeded: false
            )
        }

        let results = await runner.run(tasks: tasks)
        let sections = results.map { result in
            """
            ## \(result.subagentName)
            Task: \(result.task)
            \(result.succeeded ? "Result:\n" + result.outcome : "FAILED: " + (result.errorSummary ?? "unknown error"))
            """
        }
        return DispatchOutput(output: sections.joined(separator: "\n\n"), succeeded: results.contains(where: \.succeeded))
    }

    /// 从工具参数解析出 [SubagentTask]；解码失败或字段缺失的条目被丢弃。
    private static func parseTasks(_ toolCall: ToolCall) -> [SubagentTask] {
        guard let args = try? toolCall.decodedArguments(),
              let raw = args["tasks"] as? [[String: Any]] else {
            return []
        }
        return raw.prefix(4).compactMap { dict in
            guard let rawType = dict["subagent_type"] as? String,
                  let rawPrompt = dict["prompt"] as? String else {
                return nil
            }
            let type = rawType.trimmingCharacters(in: .whitespacesAndNewlines)
            let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !type.isEmpty, type.count <= 80,
                  !prompt.isEmpty, prompt.count <= 4_000 else { return nil }
            return SubagentTask(subagentType: type, prompt: prompt)
        }
    }
}
