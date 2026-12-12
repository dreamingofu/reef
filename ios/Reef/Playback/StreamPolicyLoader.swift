import Foundation

/// Asks the current server what playback may do (`/api/sources` for the providers that are on, `/api/settings` for the
/// library, `prefer_library` / `yt_personalize` / `ytmusic`) and hands the answer to the player. Only the latest load for
/// the server still current lands; any failure leaves the policy unknown (nil), which streams every track's own id
/// and sends no personalisation. A server change outdates every load still on its way, even one for an address that
/// comes back (A → B → A).
@MainActor
final class StreamPolicyLoader {
    private var generation = 0

    /// Called synchronously on every server change, before any new load starts.
    func serverDidChange() {
        generation += 1
    }

    func load(using api: ReefAPI, into playback: PlaybackController, currentServer: () -> ServerAddress) async {
        generation += 1
        let current = generation
        async let sources = api.sources()
        async let settings = api.playbackSettings()
        let policy: StreamPolicy?
        do {
            let enabled = try await sources
            policy = StreamPolicy(enabledSources: Set(enabled.map(\.key)), settings: try await settings)
        } catch {
            Log.playback.info("Playback policy unknown: \(ReefAPIError.message(for: error), privacy: .public)")
            policy = nil
        }
        guard current == generation, !Task.isCancelled, currentServer() == api.server else { return }
        playback.updatePolicy(policy, for: api.server)
    }
}
