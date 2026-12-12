import AVFoundation

/// `MediaEngine` over one `AVPlayer`, streaming `/api/stream/<id>` progressively (Range requests, no downloads).
///
/// KVO and notification callbacks are delivered to the main actor and tagged with the item they observed (its
/// `MediaLoadID`, or its identity for player-level KVO), so a callback from a replaced item is dropped here and
/// again by the controller.
@MainActor
final class AVPlayerEngine: MediaEngine {
    var onEvent: ((MediaLoadID, MediaEvent) -> Void)?

    private let player = AVPlayer()
    private var currentID: MediaLoadID?
    private var currentItem: ObjectIdentifier?
    private var itemObservation: NSKeyValueObservation?
    private var itemTokens: [any NSObjectProtocol] = []
    private var controlObservation: NSKeyValueObservation?
    private var timeObserver: Any?

    init() {
        player.actionAtItemEnd = .pause
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let seconds = time.seconds
            MainActor.assumeIsolated {
                self?.emitCurrent(.progress(seconds))
            }
        }
        controlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            // Which item this status is about is captured now, before the hop: by the time the main actor runs
            // the task, the player may already hold the next item.
            let status = player.timeControlStatus
            let item = player.currentItem.map(ObjectIdentifier.init)
            Task { @MainActor in
                self?.controlStatusChanged(status, item: item)
            }
        }
    }

    func load(_ url: URL, id: MediaLoadID) {
        detachItem()
        currentID = id
        let item = AVPlayerItem(url: url)
        currentItem = ObjectIdentifier(item)
        itemObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            let status = item.status
            let duration = item.duration.seconds
            let failure = item.error.map(Self.describe)
            Task { @MainActor in
                self?.itemStatusChanged(status, duration: duration, failure: failure, id: id)
            }
        }
        let center = NotificationCenter.default
        itemTokens = [
            center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    self?.emit(.ended, id: id)
                }
            },
            center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) {
                [weak self] note in
                let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? any Error
                let failure = error.map(Self.describe) ?? "Playback stopped before the end."
                MainActor.assumeIsolated {
                    self?.emit(.failed(failure), id: id)
                }
            },
        ]
        player.replaceCurrentItem(with: item)
    }

    func play() {
        player.play()
    }

    func pause() {
        player.pause()
    }

    func seek(to seconds: Double) {
        guard let id = currentID else { return }
        // AVPlayer calls this for every seek, with `finished == false` when a newer one overtook it.
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor in
                self?.emit(.seekCompleted, id: id)
            }
        }
    }

    func stop() {
        detachItem()
        currentID = nil
        currentItem = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    // MARK: - Callbacks

    private func detachItem() {
        itemObservation?.invalidate()
        itemObservation = nil
        itemTokens.forEach(NotificationCenter.default.removeObserver)
        itemTokens = []
    }

    private func itemStatusChanged(_ status: AVPlayerItem.Status, duration: Double, failure: String?, id: MediaLoadID) {
        switch status {
        case .readyToPlay:
            emit(.ready(duration: duration.isFinite && duration > 0 ? duration : nil), id: id)
        case .failed:
            emit(.failed(failure ?? "The stream couldn't be opened."), id: id)
        default:
            break
        }
    }

    private func controlStatusChanged(_ status: AVPlayer.TimeControlStatus, item: ObjectIdentifier?) {
        guard item != nil, item == currentItem else { return }
        switch status {
        case .playing:
            emitCurrent(.playing)
        case .waitingToPlayAtSpecifiedRate:
            emitCurrent(.waiting)
        default:
            break
        }
    }

    private func emitCurrent(_ event: MediaEvent) {
        guard let currentID else { return }
        emit(event, id: currentID)
    }

    private func emit(_ event: MediaEvent, id: MediaLoadID) {
        guard id == currentID else { return }
        onEvent?(id, event)
    }

    /// The error with its domain and code (and the underlying one), which is what tells a codec problem apart
    /// from a network one in logs.
    nonisolated private static func describe(_ error: any Error) -> String {
        let ns = error as NSError
        var text = "\(ns.localizedDescription) [\(ns.domain) \(ns.code)]"
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            text += " ← [\(underlying.domain) \(underlying.code)]"
        }
        return text
    }
}
