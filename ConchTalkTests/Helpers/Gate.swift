/// 文件说明：Gate，让测试的一方等到另一方放行，不用猜要等多久。

/// Gate：
/// 打开之前，`wait()` 一直等；打开之后立即返回。
actor Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }
}
