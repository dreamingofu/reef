import Foundation
import Testing
@testable import Reef

/// `SourceCatalog.refresh` (same server only, list kept on screen) and `serverDidChange` (late answers dropped,
/// even for an address that comes back).
@MainActor
struct SourceCatalogRefreshTests {
    private let transport = GatedTransport()
    private let a = ServerAddress("http://a.test")!
    private let b = ServerAddress("http://b.test")!
    private let catalog = SourceCatalog()

    static let one = #"[{"key":"yt","name":"YouTube","default":true}]"#
    static let two = #"[{"key":"yt","name":"YouTube","default":true},{"key":"qb","name":"Qobuz","requires_connection":true}]"#

    private func api(_ server: ServerAddress) -> ReefAPI {
        ReefAPI(server: server, transport: transport)
    }

    private func keys(on server: ServerAddress) -> [String]? {
        catalog.sources(on: server).value?.map(\.key)
    }

    private func loaded(on server: ServerAddress) async {
        let load = Task { await catalog.load(using: api(server)) }
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: server.baseURL.host() ?? "", path: "/api/sources", body: Self.one))
        await load.value
    }

    @Test func refreshKeepsTheListUntilTheNewOneArrives() async {
        await loaded(on: a)
        let refresh = Task { await catalog.refresh(using: api(a)) }
        #expect(await transport.waitForRequests(1))
        #expect(keys(on: a) == ["yt"])  // no loading flash
        #expect(transport.succeed(host: "a.test", path: "/api/sources", body: Self.two))
        await refresh.value
        #expect(keys(on: a) == ["yt", "qb"])
    }

    @Test func aFailedRefreshKeepsTheList() async {
        await loaded(on: a)
        let refresh = Task { await catalog.refresh(using: api(a)) }
        #expect(await transport.waitForRequests(1))
        #expect(transport.fail(host: "a.test", path: "/api/sources"))
        await refresh.value
        #expect(keys(on: a) == ["yt"])
    }

    @Test func refreshNeverAdoptsAnotherServer() async {
        await loaded(on: a)
        await catalog.refresh(using: api(b))
        #expect(transport.requests.count == 1 && keys(on: a) == ["yt"])
        catalog.serverDidChange()
        await catalog.refresh(using: api(a))  // nothing loaded any more: a refresh doesn't start a load
        #expect(transport.requests.count == 1)
    }

    @Test func anOlderRefreshLandingLastIsDropped() async {
        await loaded(on: a)
        let first = Task { await catalog.refresh(using: api(a)) }
        #expect(await transport.waitForRequests(1))
        let second = Task { await catalog.refresh(using: api(a)) }
        #expect(await transport.waitForRequests(2))
        #expect(transport.succeed(host: "a.test", path: "/api/sources", body: Self.two, newest: true))
        await second.value
        #expect(transport.succeed(host: "a.test", path: "/api/sources", body: Self.one))
        await first.value
        #expect(keys(on: a) == ["yt", "qb"])
    }

    @Test func aRefreshFromBeforeABACannotResurrectTheOldList() async {
        await loaded(on: a)
        let stale = Task { await catalog.refresh(using: api(a)) }
        #expect(await transport.waitForRequests(1))
        catalog.serverDidChange()  // a → b
        catalog.serverDidChange()  // b → a
        let load = Task { await catalog.load(using: api(a)) }
        #expect(await transport.waitForRequests(2))
        #expect(transport.succeed(host: "a.test", path: "/api/sources", body: Self.two))  // the stale refresh
        await stale.value
        #expect(catalog.sources(on: a) == .loading)
        #expect(transport.succeed(host: "a.test", path: "/api/sources", body: Self.one))
        await load.value
        #expect(keys(on: a) == ["yt"])
    }

    @Test func aLoadInFlightAtAServerChangeDoesNotStrandTheNextLoad() async {
        let first = Task { await catalog.load(using: api(a)) }
        #expect(await transport.waitForRequests(1))
        catalog.serverDidChange()
        let second = Task { await catalog.load(using: api(a)) }
        #expect(await transport.waitForRequests(2))  // a fresh request, not "a load is already on its way"
        #expect(transport.succeed(host: "a.test", path: "/api/sources", body: Self.two))
        await first.value
        #expect(transport.succeed(host: "a.test", path: "/api/sources", body: Self.one))
        await second.value
        #expect(keys(on: a) == ["yt"])
    }
}
