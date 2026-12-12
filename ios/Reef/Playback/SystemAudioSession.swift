import AVFoundation

/// The app's `AVAudioSession`: long-form playback, activated before audio starts, and the interruption /
/// route-change notifications forwarded to the controller.
@MainActor
final class SystemAudioSession: AudioSessionControlling {
    private var observers: [any NSObjectProtocol] = []

    func configure() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, policy: .longFormAudio)
        } catch {
            Log.system.error("Audio session category failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func activate() throws {
        try AVAudioSession.sharedInstance().setActive(true)
    }

    func forwardEvents(to controller: PlaybackController) {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) {
                [weak controller] note in
                let info = note.userInfo ?? [:]
                let type = (info[AVAudioSessionInterruptionTypeKey] as? UInt)
                    .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
                let options = AVAudioSession.InterruptionOptions(
                    rawValue: info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                )
                MainActor.assumeIsolated {
                    switch type {
                    case .began:
                        controller?.interruptionBegan()
                    case .ended:
                        controller?.interruptionEnded(shouldResume: options.contains(.shouldResume))
                    default:
                        break
                    }
                }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) {
                [weak controller] note in
                let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                    .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                guard reason == .oldDeviceUnavailable else { return }
                MainActor.assumeIsolated {
                    controller?.outputDeviceBecameUnavailable()
                }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session,
                               queue: .main) { [weak self, weak controller] _ in
                // The media server restarted: every player object is gone. Reconfigure and stop cleanly; the
                // listener starts again by hand.
                MainActor.assumeIsolated {
                    self?.configure()
                    controller?.pause()
                }
            },
        ]
    }
}
