/// 文件说明：Duration+Seconds，把 Duration 换算成秒数。
import Foundation

nonisolated extension Duration {
    /// 以秒为单位的浮点值。
    var seconds: TimeInterval { self / .seconds(1) }
}
