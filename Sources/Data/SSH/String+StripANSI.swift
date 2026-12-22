/// 文件说明：String+StripANSI，清理终端 ANSI 转义序列。
import Foundation

nonisolated extension String {
    /// strippingANSIEscapes：移除常见 ANSI 转义序列，保留纯文本内容。
    func strippingANSIEscapes() -> String {
        replacingOccurrences(
            of: #"\u{001B}\[[0-9;?]*[ -/]*[@-~]"#,
            with: "",
            options: .regularExpression
        )
    }

    /// 进度条会用回车反复重写同一行，只保留每行最后一次写入的内容，与终端里看到的一致。
    func resolvingCarriageReturns() -> String {
        // Swift 把 \r\n 当成一个字符，先统一成 \n
        let text = replacingOccurrences(of: "\r\n", with: "\n")
        guard text.contains("\r") else { return text }
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.split(separator: "\r").last.map(String.init) ?? "" }
            .joined(separator: "\n")
    }
}
