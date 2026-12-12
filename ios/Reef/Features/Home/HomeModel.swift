import Foundation
import Observation

@MainActor
@Observable
final class HomeModel {
    private(set) var feed: LoadState<HomeFeed> = .idle
    /// What goes with the feed on Home itself; each loads on its own and the feed never waits for it.
    let history = HomeHistoryModel()
    let artist = HomeArtistModel()
    /// The mix whose radio is loading.
    private(set) var loadingMix: String?
    var message: String?
    private var stateServer: ServerAddress?
    @ObservationIgnored private var loadGeneration = 0
    /// The request on its way, shared by everyone who asks meanwhile.
    @ObservationIgnored private var request: (server: ServerAddress, task: Task<Void, Never>)?
    /// The app's one `loadUntilReady`: no page owns it, so leaving one never ends it.
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var radioGeneration = 0

    func feed(on server: ServerAddress) -> LoadState<HomeFeed> {
        stateServer == server ? feed : .loading
    }

    /// Asks for Home now (or waits for the answer already on its way) and keeps asking until it is ready, whichever
    /// page shows. Called for every server and on every return to Home.
    func refresh(using api: ReefAPI) {
        run?.cancel()
        run = Task { await loadUntilReady(using: api) }
    }

    /// For Search, whose tiles are Home's: asks again only when the last answer was a failure.
    func recover(using api: ReefAPI) {
        guard case .failed = feed(on: api.server) else { return }
        refresh(using: api)
    }

    /// Loads Home, and again after each of `pauses` while the server says it is still filling it (a first build, or
    /// Spotify's playlists being read and linked). Ends when it is cancelled or the server changes.
    func loadUntilReady(using api: ReefAPI,
                        pauses: [Duration] = [.seconds(8), .seconds(15), .seconds(30), .seconds(60)]) async {
        await load(using: api)
        for pause in pauses {
            guard stateServer == api.server, feed.value?.stale == true else { return }
            do {
                try await Task.sleep(for: pause)
            } catch {
                return
            }
            guard stateServer == api.server else { return }
            await load(using: api)
        }
    }

    /// One request at a time per server: asked again before the answer, this waits for that one. The answer counts
    /// even when whoever asked has left.
    func load(using api: ReefAPI) async {
        if let request, request.server == api.server {
            await request.task.value
            return
        }
        request?.task.cancel()
        let task = Task { await fetch(using: api) }
        request = (api.server, task)
        await task.value
    }

    private func fetch(using api: ReefAPI) async {
        loadGeneration += 1
        let generation = loadGeneration
        if stateServer != api.server {
            stateServer = api.server
            feed = .loading
            loadingMix = nil
            radioGeneration += 1
        } else if !feed.isLoaded {
            feed = .loading
        }
        let result: LoadState<HomeFeed>
        do {
            result = .loaded(try await api.home())
        } catch {
            result = .failed(ReefAPIError.message(for: error))
        }
        // Another server's request took over: this answer is nobody's.
        guard generation == loadGeneration, stateServer == api.server, !Task.isCancelled else { return }
        request = nil
        if case .failed = result, feed.isLoaded { return }
        feed = result
    }

    /// Plays the mix's radio once it loads (or says why it can't): only the latest tap, only while
    /// `currentServer()` is still the one it came from, and only if the player had no command since the tap
    /// (`revision`, the player's `commandRevision` then). A late radio never overrides a newer song, Play, Pause,
    /// skip, seek, stop or a lost output device, and a mix nobody wants any more doesn't report its failure.
    func startMix(_ mix: MixSeed, using api: ReefAPI, playback: PlaybackController, revision: UInt64,
                  currentServer: () -> ServerAddress) async {
        guard let outcome = await radio(for: mix, using: api),
              playback.commandRevision == revision, currentServer() == api.server else { return }
        switch outcome {
        case .success(let tracks):
            playback.play(tracks, startingAt: 0)
        case .failure(let error):
            message = "Couldn't start the \(mix.name) mix. \(ReefAPIError.message(for: error))"
        }
    }

    /// The mix's radio (a YouTube seed), or the seed alone for another source; nil once a later tap or another
    /// server overtook it.
    func radio(for mix: MixSeed, using api: ReefAPI) async -> Result<[Track], any Error>? {
        guard mix.hasRadio else { return .success([mix.seed]) }
        radioGeneration += 1
        let generation = radioGeneration
        loadingMix = mix.seed.id
        defer {
            if generation == radioGeneration {
                loadingMix = nil
            }
        }
        do {
            let tracks = try await api.radio(mix.seed.id)
            guard generation == radioGeneration, stateServer == api.server, !Task.isCancelled else { return nil }
            return .success(tracks.isEmpty ? [mix.seed] : tracks)
        } catch {
            guard generation == radioGeneration, stateServer == api.server, !Task.isCancelled else { return nil }
            return .failure(error)
        }
    }
}
