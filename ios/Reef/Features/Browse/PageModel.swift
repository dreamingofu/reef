import Foundation
import Observation

/// Loads one page (an album, an artist, a playlist, a mood...). Only the latest load publishes, and only for the
/// page and server it was asked for: an answer for a page the listener has left, or another server, is dropped.
@MainActor
@Observable
final class PageModel<Page: Equatable & Sendable> {
    struct Key: Hashable, Sendable {
        let server: ServerAddress
        let id: String
    }

    private(set) var state: LoadState<Page> = .idle
    private var stateKey: Key?
    @ObservationIgnored private var generation = 0

    func state(for key: Key) -> LoadState<Page> {
        stateKey == key ? state : .loading
    }

    func load(_ id: String, using api: ReefAPI, fetch: @escaping @Sendable (ReefAPI) async throws -> Page) async {
        generation += 1
        let current = generation
        let key = Key(server: api.server, id: id)
        if stateKey != key {
            stateKey = key
            state = .loading
        } else if case .loaded = state {
            // A refresh keeps the page it replaces until then.
        } else {
            state = .loading
        }
        let result: LoadState<Page>
        do {
            result = .loaded(try await fetch(api))
        } catch let error as ReefAPIError where error.status == 404 {
            result = .failed("Not found. It may have been removed, or the link is wrong.")
        } catch {
            result = .failed(ReefAPIError.message(for: error))
        }
        guard current == generation, stateKey == key, !Task.isCancelled else { return }
        if case .failed = result, case .loaded = state { return }
        state = result
    }
}
