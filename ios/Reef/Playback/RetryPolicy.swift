/// How often and how late a failed stream is reloaded before playback gives up on the track.
struct RetryPolicy: Equatable, Sendable {
    /// One delay per retry; the count is the maximum number of retries for one track.
    let delays: [Duration]

    /// Three retries, after 1, 2 and 4 seconds.
    static let standard = RetryPolicy(delays: [.seconds(1), .seconds(2), .seconds(4)])

    var maxRetries: Int { delays.count }

    /// The wait before retry number `attempt` (1-based), or nil once retries are used up.
    func delay(beforeAttempt attempt: Int) -> Duration? {
        delays.indices.contains(attempt - 1) ? delays[attempt - 1] : nil
    }
}
