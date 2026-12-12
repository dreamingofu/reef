import Foundation

/// The composition root: the app-lifetime objects, created once by `ReefApp`.
@MainActor
final class AppDependencies {
    let settings: ServerSettings
    let playback: PlaybackController
    let library = LibraryModel()
    let playlists = PlaylistStore()
    let sources: SourceCatalog
    let connections: ProviderConnections
    let jobs: KeepJobsModel
    let artwork: ArtworkLoader
    let spotifyArtwork: SpotifyArtworkResolver
    let artistPhotos: ArtistPhotos
    let lyrics = LyricsModel()
    let searchHistory: SearchHistory
    private let audioSession: SystemAudioSession
    private let remoteCommands = RemoteCommandBinder()
    private let policyLoader = StreamPolicyLoader()

    init(configuration: LaunchConfiguration = .current) {
        let transport: any HTTPTransport
        let engine: any MediaEngine
        let defaults: UserDefaults
        let sessions: (any PlaybackSessionStoring)?
        let authenticator: (any WebAuthenticating)?
        let artworkDisk: ArtworkDiskCache?
        /// Which Spotify art and artist photos were chosen (never the covers themselves).
        let artworkChoices: ArtworkDiskCache?
        #if DEBUG
        if configuration.usesFixtures {
            let fixtures = FixtureTransport(server: FixtureServer(failNextDelete: configuration.fixtureDeleteFails))
            transport = configuration.fixtureSpotifyArtwork ? SpotifyArtworkFixtureTransport(base: fixtures) : fixtures
            engine = SimulatedMediaEngine()
            defaults = Self.fixtureDefaults()
            sessions = Self.fixtureSessions(keep: configuration.keepsFixtureSession)
            // Verification pages are never opened under fixtures: a fake answers from the launch arguments.
            authenticator = FixtureWebAuthenticator(mode: configuration.fixtureWebAuth)
            artworkDisk = nil
            artworkChoices = nil
        } else {
            transport = URLSessionTransport()
            engine = AVPlayerEngine()
            defaults = .standard
            // The unit tests' host app never reads or writes the simulator's saved session.
            sessions = configuration.isUnitTestHost ? nil : FileSessionStore.standard()
            authenticator = nil
            // Nor its saved covers: unit tests give their loaders their own folders.
            artworkDisk = configuration.isUnitTestHost ? nil : ArtworkDiskCache.standard()
            artworkChoices = configuration.isUnitTestHost ? nil : ArtworkDiskCache.standardIndexes()
        }
        #else
        transport = URLSessionTransport()
        engine = AVPlayerEngine()
        defaults = .standard
        sessions = FileSessionStore.standard()
        authenticator = nil
        artworkDisk = ArtworkDiskCache.standard()
        artworkChoices = ArtworkDiskCache.standardIndexes()
        #endif
        let settings = ServerSettings(defaults: defaults, transport: transport)
        searchHistory = SearchHistory(defaults: defaults)
        let sources = SourceCatalog()
        self.settings = settings
        self.sources = sources
        connections = ProviderConnections(catalog: sources, currentServer: { settings.address },
                                          authenticator: authenticator)
        artwork = ArtworkLoader(transport: transport, server: settings.address, disk: artworkDisk)
        let spotifyArtwork = SpotifyArtworkResolver(api: { settings.api }, disk: artworkChoices)
        self.spotifyArtwork = spotifyArtwork
        artistPhotos = ArtistPhotos(server: settings.address, disk: artworkChoices)
        // Spotify art counts only while this server's source list keeps Spotify (unknown until it loads).
        sources.sourcesDidChange = { [weak sources] in
            guard let sources else { return }
            spotifyArtwork.sourcesDidChange(sources.lacks("sp", on: settings.address) ? .off : .allowed)
        }
        jobs = KeepJobsModel(sleeper: TaskSleeper())
        audioSession = SystemAudioSession()
        audioSession.configure()
        playback = PlaybackController(
            api: settings.api,
            engine: engine,
            audioSession: audioSession,
            nowPlaying: SystemNowPlaying(artwork: artwork, spotifyArtwork: spotifyArtwork),
            sleeper: TaskSleeper(),
            sessionStore: sessions,
            listens: ListenReporter(sender: APIListenSender(), background: SystemBackgroundTasks())
        )
        audioSession.forwardEvents(to: playback)
        // A Connect, a Disconnect or the owner's Refresh can change which id a track streams: the same server's
        // policy is asked again. The closure holds the loader, player and settings, never `connections` itself.
        let policyLoader = policyLoader
        let playback = playback
        connections.sourcesChanged = { api in
            await policyLoader.load(using: api, into: playback, currentServer: { settings.address })
        }
        remoteCommands.bind(to: playback)
        jobs.onKeepFinished = Self.keepFinishedHandler(library: library, settings: settings)
        library.onKeptDeleted = { [jobs] ids, server in jobs.keptCopyDeleted(ids, on: server) }
        // The last queue on this server, paused; nothing loads until Play.
        playback.restoreSession()
    }

    /// Asks the current server what playback may do (library copies, personalisation); again on every return to
    /// the foreground, since the web app can change the settings.
    func refreshPlaybackPolicy() async {
        let settings = settings
        await policyLoader.load(using: settings.api, into: playback, currentServer: { settings.address })
    }

    /// The app left the foreground: save the queue, report the play so far and write the artwork choices.
    func didEnterBackground() {
        playback.appDidEnterBackground()
        let (spotifyArtwork, artistPhotos) = (spotifyArtwork, artistPhotos)
        Task {
            await spotifyArtwork.flush()
            await artistPhotos.flush()
        }
    }

    /// The app is in the foreground again.
    func didBecomeActive() {
        playback.appDidBecomeActive()
    }

    /// A keep finished on `api.server`: reload the kept list there, unless the server changed before the reload
    /// ran (a queued old callback must not make the library adopt the old server again).
    static func keepFinishedHandler(library: LibraryModel, settings: ServerSettings) -> @MainActor (ReefAPI) -> Void {
        { api in
            Task {
                guard settings.address == api.server else { return }
                await library.reloadKept(using: api)
            }
        }
    }

    /// The server address changed: stop playback and forget everything the old server said (its source list and
    /// service connections too, even when the address comes back: A → B → A).
    func serverDidChange() {
        // First, so a cover asked for while the rest resets already belongs to the new server.
        artwork.serverDidChange(to: settings.address)
        spotifyArtwork.serverDidChange()
        artistPhotos.serverDidChange(to: settings.address)
        policyLoader.serverDidChange()
        playback.serverDidChange(to: settings.api)
        sources.serverDidChange()
        connections.serverDidChange()
        lyrics.reset()
        Task { await refreshPlaybackPolicy() }
        library.serverDidChange()
        playlists.serverDidChange()
        jobs.serverDidChange()
    }

    #if DEBUG
    /// A throwaway defaults domain, emptied at every fixture launch.
    private static func fixtureDefaults() -> UserDefaults {
        let name = "com.dreamingofu.reef.uitest-fixtures"
        guard let defaults = UserDefaults(suiteName: name) else { return .standard }
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// A scratch folder for fixture sessions, emptied at launch unless the test relaunches to check restoring.
    private static func fixtureSessions(keep: Bool) -> FileSessionStore {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "reef-uitest-sessions", directoryHint: .isDirectory)
        if !keep {
            try? FileManager.default.removeItem(at: directory)
        }
        return FileSessionStore(directory: directory)
    }
    #endif
}
