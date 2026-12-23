/// 文件说明：RepeatedCallDetector，发现模型在原地打转：同样的调用反复得到同样的结果。
import Foundation

/// RepeatedCallDetector：
/// 调用和结果都相同才算重复。改动服务器的调用之后重新计数，改完再检查一遍是正常的。
nonisolated struct RepeatedCallDetector {
    /// 出现这么多次时提醒模型换个做法。
    static let noticeCount = 3
    /// 出现这么多次时不再继续执行。
    static let stopCount = 5
    /// 等后台命令结束时本来就要反复查询。
    static let exemptTools: Set<String> = [PollBackgroundCommandTool.toolName]

    private struct Entry: Hashable {
        let tool: String
        let arguments: Data
        let result: String
    }

    private var counts: [Entry: Int] = [:]

    /// 记下一次调用，返回同样的调用和结果到现在一共出现了几次。
    mutating func record(_ call: ToolCall, output: String, changedState: Bool) -> Int {
        guard !changedState else {
            counts.removeAll()
            return 1
        }
        guard !Self.exemptTools.contains(call.toolName) else { return 1 }
        let entry = Entry(tool: call.toolName, arguments: Self.canonicalArguments(of: call), result: output)
        counts[entry, default: 0] += 1
        return counts[entry, default: 1]
    }

    static func notice(count: Int) -> String {
        "[This exact call has now returned the same result \(count) times. Repeating it will not help: change the approach, or answer with what you have. To wait for something, run it in the background and poll it, or wait inside a single command.]"
    }

    /// 参数去掉说明文字并按键排序：模型每次写的说明都可能不同。
    private static func canonicalArguments(of call: ToolCall) -> Data {
        guard var arguments = try? call.decodedArguments() else { return call.argumentsJSON }
        arguments["explanation"] = nil
        return (try? JSONSerialization.data(withJSONObject: arguments, options: .sortedKeys)) ?? call.argumentsJSON
    }
}
