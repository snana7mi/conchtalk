/// 文件说明：TokenEstimator，CJK 感知的 token 数估算。
import Foundation

/// TokenEstimator：
/// 基于 ASCII run flush 模式的 CJK 感知 token 估算实现。
/// - ASCII/Latin 字符：每 4 字符约 1 token。
/// - CJK 字符（常用汉字、扩展 A、日文标点）：每字符约 2 token。
nonisolated struct TokenEstimator: Sendable {
    /// 判断 unicode scalar 是否属于 CJK 范围。
    private func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 0x4E00 && scalar.value <= 0x9FFF ||
        scalar.value >= 0x3400 && scalar.value <= 0x4DBF ||
        scalar.value >= 0x3000 && scalar.value <= 0x303F
    }

    func estimateTokens(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var tokens = 0
        var asciiRun = 0
        for scalar in text.unicodeScalars {
            if isCJK(scalar) {
                // 先 flush 累积的 ASCII run
                if asciiRun > 0 { tokens += max(asciiRun / 4, 1); asciiRun = 0 }
                tokens += 2
            } else {
                asciiRun += 1
            }
        }
        // flush 尾部 ASCII run
        if asciiRun > 0 { tokens += max(asciiRun / 4, 1) }
        return tokens
    }

    /// 估算单条消息发送给 AI 时实际占用的 token。
    /// 工具调用按参数和发给模型的结果计算（`write_file` 的参数里是整个文件，不能漏掉），
    /// 推理文本也计入：部分服务商要求原样带回。
    func estimateTokens(for message: Message) -> Int {
        var total: Int
        if let call = message.toolCall {
            total = estimateTokens(String(decoding: call.argumentsJSON, as: UTF8.self))
                + estimateTokens(ToolResultText.text(for: message))
        } else {
            total = estimateTokens(message.content) + estimateTokens(message.toolOutput ?? "")
        }
        total += estimateTokens(message.reasoningContent ?? "")
        return total
    }
}
