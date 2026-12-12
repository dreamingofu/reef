import Foundation

struct URLSessionTransport: HTTPTransport {
    let session: URLSession

    /// An ephemeral session: no cookie or credential storage, short request timeout (the API is on the tailnet).
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }

    init(session: URLSession = URLSessionTransport.makeSession()) {
        self.session = session
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ReefAPIError.notHTTP
        }
        return (data, http)
    }

    /// Streams the body and stops the download (cancelling its task) as soon as it is known to exceed `limit`;
    /// an error status ends it at the headers.
    func artworkData(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        let task = bytes.task
        guard let http = response as? HTTPURLResponse else {
            task.cancel()
            throw ReefAPIError.notHTTP
        }
        guard (200..<300).contains(http.statusCode) else {
            task.cancel()
            return (Data(), http)
        }
        guard http.expectedContentLength <= Int64(limit) else {
            task.cancel()
            throw ArtworkTooLarge()
        }
        var data = Data()
        data.reserveCapacity(Int(max(http.expectedContentLength, 0)))
        do {
            for try await byte in bytes {
                guard data.count < limit else { throw ArtworkTooLarge() }
                data.append(byte)
            }
        } catch {
            task.cancel()
            throw error
        }
        return (data, http)
    }
}
