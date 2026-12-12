/// A transport command from the lock screen, Control Center, headphones or CarPlay.
enum RemoteCommand: Equatable, Sendable {
    case play
    case pause
    case togglePlayPause
    case next
    case previous
    case seek(to: Double)
}
