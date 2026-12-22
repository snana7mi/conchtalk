/// 文件说明：ScriptedAPI，按顺序给出预先写好的 HTTP 回应，用来测试 AI 请求的解析与重试。
import Foundation

/// ScriptedAPI：
/// 每个实例有自己的回应队列，测试可以并行运行。回应用完后再请求会得到 500。
nonisolated final class ScriptedAPI: Sendable {
    enum Reply: Sendable {
        /// `cutOff` 不为空时，正文发完后连接以这个错误断开。
        case http(status: Int = 200, headers: [String: String] = [:], body: String, cutOff: URLError.Code? = nil)
        /// 还没得到回应就失败。
        case failure(URLError.Code)
    }

    private let id = UUID().uuidString
    private let replies: LockedBox<[Reply]>
    private let received = LockedBox<[(path: String, body: Data)]>([])

    init(_ replies: [Reply]) {
        self.replies = LockedBox(replies)
        StubProtocol.scripts.withValue { [id] in $0[id] = self }
    }

    var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        configuration.httpAdditionalHeaders = [StubProtocol.header: id]
        return URLSession(configuration: configuration)
    }

    /// 收到的请求正文，按先后顺序。
    var requests: [[String: Any]] {
        received.value.map { (try? JSONSerialization.jsonObject(with: $0.body)) as? [String: Any] ?? [:] }
    }

    /// 收到的请求的路径，按先后顺序。
    var paths: [String] { received.value.map(\.path) }

    fileprivate func answer(path: String, body: Data) -> Reply {
        received.withValue { $0.append((path, body)) }
        return replies.withValue { $0.isEmpty ? .http(status: 500, body: "script exhausted") : $0.removeFirst() }
    }

    /// 把多段 JSON 写成流式事件。
    static func events(_ chunks: [String], done: Bool = true) -> String {
        (chunks + (done ? ["[DONE]"] : [])).map { "data: \($0)\n\n" }.joined()
    }
}

private nonisolated final class StubProtocol: URLProtocol, @unchecked Sendable {
    static let header = "X-Scripted-API"
    static let scripts = LockedBox<[String: ScriptedAPI]>([:])

    override class func canInit(with request: URLRequest) -> Bool { request.value(forHTTPHeaderField: header) != nil }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let id = request.value(forHTTPHeaderField: Self.header) ?? ""
        guard let script = Self.scripts.value[id], let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        switch script.answer(path: url.path, body: body) {
        case .failure(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .http(let status, let headers, let text, let cutOff):
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(text.utf8))
            if let cutOff {
                client?.urlProtocol(self, didFailWithError: URLError(cutOff))
            } else {
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    /// 系统会把 `httpBody` 换成流。
    private var body: Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
            data.append(contentsOf: buffer[..<count])
        }
        return data
    }
}
