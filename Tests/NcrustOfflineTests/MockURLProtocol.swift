import Foundation

struct MockReply {
    var statusCode: Int = 200
    var headers: [String: String] = [:]
    var chunks: [Data] = []
    var chunkDelay: TimeInterval = 0
    var failError: Error? = nil
    var delayBeforeFail: TimeInterval = 0.1
}

struct RecordedRequest {
    let url: URL?
    let method: String
    let headers: [String: String]
    let bodyData: Data
    let rangeHeader: String?
    let routeKey: String
}

final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var _requests: [RecordedRequest] = []
    private static var _handler: ((RecordedRequest, Int) -> MockReply)?

    static var requests: [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    static var eapiRequests: [RecordedRequest] {
        requests.filter { $0.routeKey == "eapi" }
    }

    static var cdnRequests: [RecordedRequest] {
        requests.filter { $0.routeKey == "cdn" }
    }

    static var coverRequests: [RecordedRequest] {
        requests.filter { $0.routeKey == "cover" }
    }

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        _requests = []
        _handler = nil
    }

    static func setHandler(_ handler: @escaping (RecordedRequest, Int) -> MockReply) {
        lock.lock()
        defer { lock.unlock() }
        _handler = handler
    }

    private static func routeKey(for url: URL?) -> String {
        guard let url else { return "unknown" }
        if url.path.contains("/eapi/") { return "eapi" }
        if url.host == "cdn.test" { return "cdn" }
        if url.path.lowercased().hasSuffix(".jpg") || url.path.contains("cover") { return "cover" }
        return "other:\(url.host ?? "")"
    }

    static func readBodyData(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buf.deallocate() }
        while true {
            let n = stream.read(buf, maxLength: 4096)
            if n <= 0 { break }
            data.append(buf, count: n)
        }
        return data
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private let stateLock = NSLock()
    private var stopped = false
    private var workItems: [DispatchWorkItem] = []

    private func isStopped() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    override func startLoading() {
        let route = Self.routeKey(for: request.url)
        let body = Self.readBodyData(request)
        let recorded = RecordedRequest(
            url: request.url,
            method: request.httpMethod ?? "GET",
            headers: request.allHTTPHeaderFields ?? [:],
            bodyData: body,
            rangeHeader: request.value(forHTTPHeaderField: "Range"),
            routeKey: route
        )

        let reply: MockReply
        let index: Int
        Self.lock.lock()
        index = Self._requests.filter { $0.routeKey == route }.count
        Self._requests.append(recorded)
        let handler = Self._handler
        Self.lock.unlock()

        if let handler {
            reply = handler(recorded, index)
        } else {
            reply = MockReply(statusCode: 500, chunks: [Data()])
        }

        var headers = reply.headers
        if !headers.keys.contains(where: { $0.lowercased() == "content-length" }), reply.failError == nil {
            let totalBytes = reply.chunks.reduce(0) { $0 + $1.count }
            headers["Content-Length"] = "\(totalBytes)"
        }

        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: reply.statusCode, httpVersion: "HTTP/1.1", headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        scheduleChunks(reply.chunks, at: 0, reply: reply)
    }

    override func stopLoading() {
        stateLock.lock()
        stopped = true
        let items = workItems
        workItems.removeAll()
        stateLock.unlock()
        for item in items {
            item.cancel()
        }
    }

    private func scheduleAfter(_ delay: TimeInterval, _ block: @escaping () -> Void) {
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopped() else { return }
            block()
        }
        stateLock.lock()
        if stopped {
            stateLock.unlock()
            return
        }
        workItems.append(item)
        stateLock.unlock()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + max(0, delay), execute: item)
    }

    private func scheduleChunks(_ chunks: [Data], at index: Int, reply: MockReply) {
        guard !isStopped() else { return }
        if index < chunks.count {
            let chunk = chunks[index]
            let step: () -> Void = { [weak self] in
                guard let self, !self.isStopped() else { return }
                self.client?.urlProtocol(self, didLoad: chunk)
                self.scheduleChunks(chunks, at: index + 1, reply: reply)
            }
            if reply.chunkDelay > 0 || index > 0 {
                scheduleAfter(reply.chunkDelay, step)
            } else {
                step()
            }
            return
        }

        let finish: () -> Void = { [weak self] in
            guard let self, !self.isStopped() else { return }
            if let error = reply.failError {
                self.client?.urlProtocol(self, didFailWithError: error)
            } else {
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
        if reply.failError != nil {
            scheduleAfter(reply.delayBeforeFail, finish)
        } else {
            finish()
        }
    }
}
