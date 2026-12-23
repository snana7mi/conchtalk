/// 文件说明：String+StripANSI，清理终端 ANSI 转义序列。
import Foundation

nonisolated extension String {
    /// strippingANSIEscapes：移除终端控制序列，保留纯文本内容。
    /// 包括颜色和光标（CSI）、窗口标题和超链接（OSC）、字符集切换。
    func strippingANSIEscapes() -> String {
        // 大多数输出里没有，不必扫描一遍
        guard contains("\u{1B}") else { return self }
        // 正则在原始字符串里，转义要写成 \u001B；\u{001B} 是 Swift 的写法，正则不认识
        return replacingOccurrences(
            of: #"\u001B(?:\[[0-?]*[ -/]*[@-~]|\][^\u0007\u001B]*(?:\u0007|\u001B\\)|[()][0-9A-Za-z])"#,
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
