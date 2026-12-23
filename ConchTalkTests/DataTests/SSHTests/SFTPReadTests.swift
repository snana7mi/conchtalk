/// 文件说明：SFTPReadTests，用本机 SSH 服务端验证通过 SFTP 读取文件：内容和报告的大小对不上时也能读完。
import Foundation
import Testing
@testable import ConchTalk

@Suite("通过 SFTP 读取文件", .timeLimit(.minutes(1)))
struct SFTPReadTests {
    /// 等着读满报告的大小的话，少掉的那些字节永远等不到。
    @Test("内容比报告的大小短，读到末尾就结束", arguments: [
        (stated: 4_096, actual: 6),        // /sys 里的文件都写着 4096 字节
        (stated: 100_000, actual: 50_000), // 读取途中变短
        (stated: 100_000, actual: 0),      // 刚被清空
    ])
    func stopsAtTheEndOfTheFile(stated: Int, actual: Int) async throws {
        let content = Self.bytes(actual)
        try await withClient(files: ["/file": StandInFile(statedSize: stated, content: content)]) { client in
            let data = try await client.sftpReadFile(path: "/file")
            #expect(data == content)
        }
    }

    @Test("大小属实的文件完整读回，服务器一次给多少都一样", arguments: [0, 1, 100_000])
    func readsTheWholeFile(size: Int) async throws {
        let content = Self.bytes(size)
        try await withClient(files: ["/file": StandInFile(statedSize: size, content: content)]) { client in
            let data = try await client.sftpReadFile(path: "/file")
            #expect(data == content)
        }
    }

    /// 改成读到没有新内容为止的话，写得比读得快的日志永远读不完。
    @Test("读取途中变长的文件，只取开始时的那么多")
    func leavesOutWhatIsAddedMeanwhile() async throws {
        let content = Self.bytes(100_000)
        try await withClient(files: ["/file": StandInFile(statedSize: 40_000, content: content)]) { client in
            let data = try await client.sftpReadFile(path: "/file")
            #expect(data == content.prefix(40_000))
        }
    }

    /// /dev/zero 的大小也是 0，读起来却没有尽头。
    @Test("大小是 0 的文件不去读内容")
    func zeroSizeIsNotRead() async throws {
        try await withClient(files: ["/dev/zero": StandInFile(statedSize: 0, content: Data(count: 1_000))]) { client in
            let data = try await client.sftpReadFile(path: "/dev/zero")
            #expect(data.isEmpty)
        }
    }

    @Test("read_file 能读出内核文件的内容")
    func readFileToolReadsKernelFiles() async throws {
        let path = "/sys/class/net/lo/mtu"
        try await withClient(files: [path: StandInFile(statedSize: 4_096, content: Data("65536\n".utf8))]) { client in
            let result = try await ReadFileTool().execute(arguments: ["path": path, "explanation": "test"], sshClient: client)
            #expect(result.output == "File: \(path) (6 bytes)\n---\n65536\n")
        }
    }

    // MARK: - 装配

    private static func bytes(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 / 7) })
    }

    /// 读取停不下来时取消也没有用，测试自己的时限会一直等下去。所以到时断开连接，让读取失败。
    private func withClient(files: [String: StandInFile], _ body: (NIOSSHClient) async throws -> Void) async throws {
        let fixture = try await LoopbackSSHFixture(files: files)
        try await fixture.connectAccepting()
        let client = try #require(fixture.manager.getClient(for: fixture.server.id))
        let limit = Task {
            try await Task.sleep(for: .seconds(10))
            Issue.record("10 秒还没有读完")
            await fixture.tearDown()
        }
        defer { limit.cancel() }
        try await body(client)
        await fixture.tearDown()
    }
}
