import Foundation

/// Sends one HTTP request. The app uses `URLSessionTransport`; tests and UI fixtures substitute canned answers.
protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// An image body of at most `limit` bytes; a larger one fails (`ArtworkTooLarge`) without being kept whole.
    func artworkData(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse)
}

extension HTTPTransport {
    /// Canned transports answer in one piece: the limit is checked afterwards.
    func artworkData(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await data(for: request)
        guard data.count <= limit else { throw ArtworkTooLarge() }
        return (data, response)
    }
}

/// A cover bigger than the loader takes.
struct ArtworkTooLarge: Error {}
