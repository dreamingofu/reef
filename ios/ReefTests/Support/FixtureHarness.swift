import Foundation
import Synchronization
@testable import Reef

/// A `FixtureServer` as the server, with requests that can be made to fail on purpose: refused before the server
/// sees them, or lost after the server has acted (the ambiguous case), each once.
final class InterceptingTransport: HTTPTransport {
    enum Failure: Sendable {
        /// The request never reaches the server.
        case beforeServer(URLError.Code)
        /// The server acts, then the answer is lost.
        case afterServer(URLError.Code)
        /// The server never sees it and "answers" with this status and body.
        case status(Int, String)
    }

    private struct Rule: Sendable {
        let method: String
        let path: String
        let failure: Failure
    }

    let server: FixtureServer
    private let rules = Mutex<[Rule]>([])

    init(server: FixtureServer = FixtureServer()) {
        self.server = server
    }

    /// The next `method` request whose path ends with `path` fails this way.
    func failNext(_ method: String, _ path: String, _ failure: Failure) {
        rules.withLock { $0.append(Rule(method: method, path: path, failure: failure)) }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path() ?? ""
        let rule = rules.withLock { rules in
            rules.firstIndex { $0.method == method && path.hasSuffix($0.path) }.map { rules.remove(at: $0) }
        }
        switch rule?.failure {
        case .beforeServer(let code):
            throw URLError(code)
        case .status(let status, let body):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        case .afterServer(let code):
            _ = try await FixtureTransport(server: server).data(for: request)
            throw URLError(code)
        case nil:
            return try await FixtureTransport(server: server).data(for: request)
        }
    }
}

extension FixtureServer {
    /// The writes the client sent (everything but GET).
    var writes: [Request] {
        requests.filter { $0.method != "GET" }
    }
}

enum TestServers {
    static let fixture = ServerAddress("http://100.78.71.110:5274")!
    static let other = ServerAddress("https://other.test")!
}
