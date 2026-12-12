import Foundation
import Synchronization
@testable import Reef

/// Holds every request until the test answers it, so the test decides the order answers arrive in.
/// Requests come in from any executor. Every request must be answered (`succeed` / `fail`), or its caller
/// waits forever; cancelling the caller does not end the wait.
final class GatedTransport: HTTPTransport {
    private struct Pending: Sendable {
        let request: URLRequest
        let continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>
    }

    private let pending = Mutex<[Pending]>([])
    private let seen = Mutex<[URLRequest]>([])

    var pendingCount: Int { pending.withLock { $0.count } }
    /// Every request received, answered or not, oldest first.
    var requests: [URLRequest] { seen.withLock { $0 } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        seen.withLock { $0.append(request) }
        return try await withCheckedThrowingContinuation { continuation in
            pending.withLock { $0.append(Pending(request: request, continuation: continuation)) }
        }
    }

    /// Waits (bounded) until at least `count` requests are waiting for an answer.
    func waitForRequests(_ count: Int, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while pendingCount < count, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        return pendingCount >= count
    }

    /// Answers the oldest (or `newest`) waiting request to `host` + `path` with 200 and `body`.
    func succeed(host: String, path: String, body: String, newest: Bool = false) -> Bool {
        answer(host: host, path: path, status: 200, body: body, newest: newest)
    }

    /// Answers the oldest waiting request to `host` + `path` with 200 and raw `data` (an image).
    func succeed(host: String, path: String, data: Data) -> Bool {
        answer(host: host, path: path, status: 200, data: data, newest: false)
    }

    /// Answers the oldest waiting request to `host` + `path` with `status` and a JSON `body` (a typed error).
    func respond(host: String, path: String, status: Int, body: String) -> Bool {
        answer(host: host, path: path, status: status, body: body, newest: false)
    }

    /// Answers the oldest (or `newest`) waiting request to `host` + `path` with an HTTP error.
    func fail(host: String, path: String, status: Int = 500, newest: Bool = false) -> Bool {
        answer(host: host, path: path, status: status, body: "", newest: newest)
    }

    private func answer(host: String, path: String, status: Int, body: String, newest: Bool) -> Bool {
        answer(host: host, path: path, status: status, data: Data(body.utf8), newest: newest)
    }

    private func answer(host: String, path: String, status: Int, data: Data, newest: Bool) -> Bool {
        let matches = { (item: Pending) in item.request.url?.host() == host && item.request.url?.path() == path }
        let match = pending.withLock { waiting in
            let index = newest ? waiting.lastIndex(where: matches) : waiting.firstIndex(where: matches)
            return index.map { waiting.remove(at: $0) }
        }
        guard let match, let url = match.request.url else { return false }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            match.continuation.resume(throwing: URLError(.badServerResponse))
            return true
        }
        match.continuation.resume(returning: (data, response))
        return true
    }
}
