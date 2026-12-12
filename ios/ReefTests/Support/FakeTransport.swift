import Foundation
@testable import Reef

/// Answers requests by URL path and records them.
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    // Only touched from the test's own task, one request at a time.
    private(set) var requests: [URLRequest] = []
    var responses: [String: (status: Int, body: String)] = [:]

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        guard let url = request.url,
              let answer = responses[url.path()],
              let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: nil, headerFields: nil)
        else {
            throw URLError(.badServerResponse)
        }
        return (Data(answer.body.utf8), response)
    }
}
