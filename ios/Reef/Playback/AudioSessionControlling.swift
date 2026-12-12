/// Activates the app's playback audio session before audio starts.
@MainActor
protocol AudioSessionControlling: AnyObject {
    func activate() throws
}
