import Foundation
import Synchronization
@testable import MeetMindCore

/// Routes requests by host to per-test handlers so suites can run in parallel.
final class StubURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, Data)
    private static let handlers = Mutex<[String: Handler]>([:])
    private static let requests = Mutex<[String: [URLRequest]]>([:])

    /// Returns a client whose requests go to `handler`.
    static func client(_ handler: @escaping Handler) -> (OllamaClient, String) {
        let (session, host) = session(handler)
        return (OllamaClient(baseURL: URL(string: "http://\(host)")!, requestTimeout: 5, session: session), host)
    }

    static func session(_ handler: @escaping Handler) -> (URLSession, String) {
        let host = "stub-\(UUID().uuidString.lowercased()).test"
        handlers.withLock { $0[host] = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return (URLSession(configuration: config), host)
    }

    static func recorded(_ host: String) -> [URLRequest] { requests.withLock { $0[host] ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host ?? ""
        var recorded = request
        if recorded.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                data.append(buffer, count: n)
            }
            stream.close()
            recorded.httpBody = data
        }
        Self.requests.withLock { $0[host, default: []].append(recorded) }
        guard let handler = Self.handlers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        do {
            let (status, data) = try handler(recorded)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

func ndjson(_ lines: [String]) -> Data { Data(lines.joined(separator: "\n").utf8) }

func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("meetmind-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func makeMigratedDatabase() async throws -> Database {
    let db = try Database(url: nil)
    try await db.migrate(Schema.migrations)
    return db
}

let integrationEnabled = ProcessInfo.processInfo.environment["MEETMIND_INTEGRATION"] == "1"
