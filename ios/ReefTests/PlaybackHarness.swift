import Foundation
@testable import Reef

/// A controller wired to fakes, plus a three-track queue. Optional parts: a transport (placeholder matches), a
/// session store, a listen sender and background time; a fixed shuffle seed.
@MainActor
struct PlaybackHarness {
    let engine = FakeMediaEngine()
    let session = FakeAudioSession()
    let nowPlaying = RecordingNowPlaying()
    let sleeper = ManualSleeper()
    let clock = ManualClock()
    let controller: PlaybackController

    static let server = ServerAddress("http://reef.test:5274")!
    static let tracks = [
        Track(id: "aaaaaaaaaa1", title: "One", artist: "A", duration: 100),
        Track(id: "nd:two", title: "Two", artist: "B", duration: 200),
        Track(id: "sc:3", title: "Three", artist: "C", duration: nil),
    ]

    init(transport: any HTTPTransport = FakeTransport(), server: ServerAddress = Self.server,
         store: (any PlaybackSessionStoring)? = nil, listens: (any ListenSending)? = nil,
         background: (any BackgroundTaskRunning)? = nil, seed: UInt64 = 7) {
        controller = PlaybackController(
            api: ReefAPI(server: server, transport: transport),
            engine: engine,
            audioSession: session,
            nowPlaying: nowPlaying,
            sleeper: sleeper,
            clock: clock,
            sessionStore: store,
            listens: listens.map { ListenReporter(sender: $0, background: background) },
            randomSeed: seed
        )
    }

    /// Starts the queue at `index` and brings that track to playing.
    func startPlaying(at index: Int = 0) {
        controller.play(Self.tracks, startingAt: index)
        engine.emit(.ready(duration: Self.tracks[index].duration))
        engine.emit(.playing)
    }

    /// `seconds` of audio heard: progress every half second, the clock moving with it.
    func listen(from start: Double, for seconds: Double) {
        var position = start
        engine.emit(.progress(position))
        while position < start + seconds - 0.001 {
            clock.advance(0.5)
            position += 0.5
            engine.emit(.progress(position))
        }
    }
}

/// Wall and monotonic time the test moves by hand.
@MainActor
final class ManualClock: PlaybackClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var uptime: Double = 1000

    func advance(_ seconds: Double) {
        now += seconds
        uptime += seconds
    }
}

/// Sessions in memory, per server; counts writes.
@MainActor
final class MemorySessionStore: PlaybackSessionStoring {
    var sessions: [ServerAddress: PlaybackSession] = [:]
    private(set) var saves: [(server: ServerAddress, session: PlaybackSession?)] = []

    func load(for server: ServerAddress) -> PlaybackSession? {
        sessions[server]
    }

    func save(_ session: PlaybackSession?, for server: ServerAddress) {
        saves.append((server, session))
        sessions[server] = session
    }
}

/// Records listen reports and pings; with `gated`, each report waits until the test answers it.
@MainActor
final class RecordingListenSender: ListenSending {
    struct Sent {
        let report: ListenReport
        let server: ServerAddress
    }

    var gated = false
    var answer = true
    private(set) var reports: [Sent] = []
    private(set) var personalPlays: [(id: String, server: ServerAddress)] = []
    private(set) var personalProgress: [(id: String, seconds: Int)] = []
    private var waiting: [CheckedContinuation<Bool, Never>] = []

    var waitingCount: Int { waiting.count }

    func sendListen(_ report: ListenReport, using api: ReefAPI) async -> Bool {
        reports.append(Sent(report: report, server: api.server))
        guard gated else { return answer }
        return await withCheckedContinuation { waiting.append($0) }
    }

    /// Answers the oldest waiting report.
    func release(stored: Bool = true) {
        guard !waiting.isEmpty else { return }
        waiting.removeFirst().resume(returning: stored)
    }

    func sendPersonalPlay(_ trackID: String, using api: ReefAPI) async {
        personalPlays.append((trackID, api.server))
    }

    func sendPersonalProgress(_ trackID: String, at seconds: Int, using api: ReefAPI) async {
        personalProgress.append((trackID, seconds))
    }
}

extension PlaybackController {
    /// The entries' track ids, in queue order.
    var queueIDs: [String] { queue.map(\.id) }
}

enum TestPolicies {
    /// A current server's: its providers, and its library as its settings say it.
    static func policy(sources: Set<String> = ["yt", "sc", "sp", "ap"], library: Bool = true, preferLibrary: Bool = true,
                       personalize: Bool = false, ytMusic: Bool = true) -> StreamPolicy {
        StreamPolicy(enabledSources: sources,
                     settings: PlaybackSettings(preferLibrary: preferLibrary, personalize: personalize, ytMusic: ytMusic,
                                                library: .init(enabled: library)))
    }

    /// An older server's: every source it has, its library and the providers retired since among them.
    static func olderServer(sources: Set<String> = TrackID.sourceKeys, preferLibrary: Bool = true) -> StreamPolicy {
        StreamPolicy(enabledSources: sources,
                     settings: PlaybackSettings(preferLibrary: preferLibrary, personalize: false, ytMusic: true))
    }
}
