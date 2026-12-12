/// Publishes `NowPlayingSnapshot`s to the system (`SystemNowPlaying`) or a test recorder. Nil clears it.
@MainActor
protocol NowPlayingPublishing: AnyObject {
    func publish(_ snapshot: NowPlayingSnapshot?)
}
