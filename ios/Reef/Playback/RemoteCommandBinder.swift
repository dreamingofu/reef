import MediaPlayer

/// Routes `MPRemoteCommandCenter` commands to `PlaybackController.perform(_:)`.
@MainActor
final class RemoteCommandBinder {
    private var targets: [(MPRemoteCommand, Any)] = []

    func bind(to controller: PlaybackController) {
        let center = MPRemoteCommandCenter.shared()
        add(center.playCommand, .play, controller)
        add(center.pauseCommand, .pause, controller)
        add(center.togglePlayPauseCommand, .togglePlayPause, controller)
        add(center.nextTrackCommand, .next, controller)
        add(center.previousTrackCommand, .previous, controller)
        let position = center.changePlaybackPositionCommand.addTarget { [weak controller] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let seconds = event.positionTime
            Task { @MainActor in
                controller?.perform(.seek(to: seconds))
            }
            return .success
        }
        targets.append((center.changePlaybackPositionCommand, position))
    }

    private func add(_ command: MPRemoteCommand, _ action: RemoteCommand, _ controller: PlaybackController) {
        command.isEnabled = true
        let target = command.addTarget { [weak controller] _ in
            Task { @MainActor in
                controller?.perform(action)
            }
            return .success
        }
        targets.append((command, target))
    }
}
