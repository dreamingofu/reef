import Foundation
import Observation

/// The server's music providers (`GET /api/sources`), for the Search source picker and "Keep". One per app. Anything else
/// an older server still lists (its library, retired providers) is left out.
@MainActor
@Observable
final class SourceCatalog {
    private(set) var sources: LoadState<[SourceInfo]> = .idle {
        didSet { sourcesDidChange?() }
    }
    private var stateServer: ServerAddress?
    @ObservationIgnored private var generation = 0
    /// Called after every change of `sources` (the app's Spotify artwork follows the list).
    @ObservationIgnored var sourcesDidChange: (@MainActor () -> Void)?

    func sources(on server: ServerAddress) -> LoadState<[SourceInfo]> {
        stateServer == server ? sources : .loading
    }

    /// The server's default source, once known.
    func defaultSource(on server: ServerAddress) -> SourceInfo? {
        guard case .loaded(let list) = sources(on: server) else { return nil }
        return list.first(where: \.isDefault) ?? list.first
    }

    /// Whether this server's loaded list leaves out `key` (a source switched off); false while it isn't loaded.
    func lacks(_ key: String, on server: ServerAddress) -> Bool {
        guard case .loaded(let list) = sources(on: server) else { return false }
        return !list.contains { $0.key == key }
    }

    func source(_ key: String, on server: ServerAddress) -> SourceInfo? {
        guard case .loaded(let list) = sources(on: server) else { return nil }
        return list.first { $0.key == key }
    }

    /// Whether a track can be kept: the server says per source; until it has (or for a source it doesn't list), only
    /// YouTube can: never the library, a catalog source or a retired provider.
    func canKeep(_ track: Track, on server: ServerAddress) -> Bool {
        guard !track.isPlaceholder else { return false }
        return source(track.sourceKey, on: server)?.canKeep ?? Self.keepsWithoutList.contains(track.sourceKey)
    }

    static let keepsWithoutList: Set<String> = ["yt"]

    /// The catalog source a track's audio is matched for ("Spotify" for an `sp:` track), else nil: the server's
    /// row when this server's list is loaded, else the catalog sources this app knows.
    func matchedAudioSource(_ track: Track, on server: ServerAddress) -> String? {
        guard !track.isPlaceholder else { return nil }
        if let source = source(track.sourceKey, on: server) {
            return source.catalogOnly ? source.name : nil
        }
        return SourceInfo.catalogNames[track.sourceKey]
    }

    /// Sources by name for a server's keys: its own list's names, else the ones this app knows; a source neither can
    /// name is counted, never shown as its key.
    func names(of keys: [String], on server: ServerAddress) -> String {
        guard !keys.isEmpty else { return "None turned on" }
        let names = keys.compactMap { key in
            source(key, on: server)?.name ?? SourceInfo.catalogNames[key] ?? Self.knownNames[key]
        }
        let unnamed = keys.count - names.count
        let rest = unnamed == 0 ? [] : [unnamed == 1 ? "1 other source" : "\(unnamed) other sources"]
        return (names + rest).joined(separator: ", ")
    }

    /// Reef's providers, in the order it names them.
    static let providerOrder = ["yt", "sc", "sp", "ap"]

    /// The providers that aren't a catalog, as Reef's server names them.
    private static let knownNames = ["yt": "YouTube", "sc": "SoundCloud"]

    /// Loads once per server (again after a failure); a load already on its way is left to finish.
    func load(using api: ReefAPI) async {
        if stateServer == api.server, sources == .loading || sources.isLoaded { return }
        generation += 1
        let current = generation
        stateServer = api.server
        sources = .loading
        let result: LoadState<[SourceInfo]>
        do {
            result = .loaded(try await Self.providers(using: api))
        } catch {
            result = .failed(ReefAPIError.message(for: error))
        }
        guard current == generation, stateServer == api.server else { return }
        sources = result
    }

    /// Asks the same server again (after the owner turned a source on): the list on
    /// screen stays until the answer, and a failed refresh keeps it. Only for the server this catalog holds; a
    /// refresh never adopts another one, and one that lands after a newer load or refresh is dropped.
    func refresh(using api: ReefAPI) async {
        guard stateServer == api.server else { return }
        generation += 1
        let current = generation
        let result: LoadState<[SourceInfo]>
        do {
            result = .loaded(try await Self.providers(using: api))
        } catch {
            result = .failed(ReefAPIError.message(for: error))
        }
        guard current == generation, stateServer == api.server else { return }
        if case .failed = result, sources.isLoaded { return }
        sources = result
    }

    private static func providers(using api: ReefAPI) async throws -> [SourceInfo] {
        try await api.sources().filter { TrackID.providers.contains($0.key) }
    }

    /// The server changed: forget its list, and drop every load or refresh still on its way (even one for an address
    /// that comes back: A → B → A).
    func serverDidChange() {
        generation += 1
        stateServer = nil
        sources = .idle
    }
}
