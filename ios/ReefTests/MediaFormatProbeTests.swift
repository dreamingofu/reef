import AVFoundation
import Testing

/// Opt-in software evidence: which formats AVPlayer opens and actually plays through `/api/stream/<id>`.
/// Runs only when `REEF_PROBE_STREAMS` is set (see `ios/README.md`); prints one `REEF_PROBE` line per stream.
/// Simulator results are not device proof.
@MainActor
struct MediaFormatProbeTests {
    nonisolated static let streams = ProbeTargets.parse("REEF_PROBE_STREAMS")

    @Test(.enabled(if: !streams.isEmpty))
    func streamsOpenAndPlayInAVPlayer() async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        try session.setActive(true)
        for (label, url) in Self.streams {
            let result = await Self.probe(url)
            print("REEF_PROBE stream=\(label) \(result)")
        }
    }

    private static func probe(_ url: URL) async -> String {
        let asset = AVURLAsset(url: url)
        var codecs = "?"
        var decoded = "-"
        do {
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            var names: [String] = []
            for track in tracks {
                for format in try await track.load(.formatDescriptions) {
                    names.append(fourCC(CMFormatDescriptionGetMediaSubType(format)))
                }
            }
            codecs = names.isEmpty ? "none" : names.joined(separator: "+")
            decoded = await decodeLoopbackCopy(url)
        } catch {
            codecs = "error(\(describe(error)))"
        }

        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        let opened = await poll(seconds: 20) { item.status != .unknown }
        guard opened, item.status == .readyToPlay else {
            let reason = item.error.map(describe) ?? "timeout"
            return "status=failed codec=\(codecs) decoded=\(decoded) error=\(reason)"
        }
        let duration = item.duration.seconds
        player.play()
        let played = await poll(seconds: 15) { player.currentTime().seconds >= 2 || item.error != nil }
        let position = player.currentTime().seconds
        let control = player.timeControlStatus.rawValue
        let waiting = player.reasonForWaitingToPlay?.rawValue ?? "-"
        let buffered = item.loadedTimeRanges.map { $0.timeRangeValue.duration.seconds }.reduce(0, +)
        let rate = player.rate
        player.pause()
        let outcome = played && item.error == nil ? "played" : "stalled"
        let log = item.errorLog()?.events.last.map { "\($0.errorDomain) \($0.errorStatusCode) \($0.errorComment ?? "")" }
        return "status=ready codec=\(codecs) decoded=\(decoded) duration=\(duration) result=\(outcome) position=\(position)"
            + " control=\(control) waiting=\(waiting) rate=\(rate) buffered=\(buffered)"
            + (item.error.map { " error=\(describe($0))" } ?? "") + (log.map { " errorLog=\($0)" } ?? "")
    }

    /// `AVAssetReader` refuses remote assets, so a synthetic loopback stream (the probe server's generated tones,
    /// never a library track) is fetched through the same `/api/stream` URL into a temporary file and decoded there.
    private static func decodeLoopbackCopy(_ url: URL) async -> String {
        guard url.host() == "127.0.0.1" else { return "skipped-remote" }
        let extensions = ["audio/mp4": "m4a", "audio/mpeg": "mp3", "audio/flac": "flac", "audio/ogg": "ogg",
                          "audio/webm": "webm"]
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            let ext = response.mimeType.flatMap { extensions[$0] } ?? "bin"
            let file = URL.temporaryDirectory.appending(path: "reef-probe-\(UUID().uuidString).\(ext)")
            try data.write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let asset = AVURLAsset(url: file)
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return "no-track" }
            return decodePCM(asset, track: track)
        } catch {
            return "error(\(describe(error)))"
        }
    }

    /// Decodes the first two seconds to linear PCM with `AVAssetReader`: codec proof that doesn't depend on an
    /// audio output device (the simulator's can fail to start).
    private static func decodePCM(_ asset: AVAsset, track: AVAssetTrack) -> String {
        do {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            reader.add(output)
            guard reader.startReading() else {
                return "error(\(reader.error.map(describe) ?? "start"))"
            }
            var frames = 0
            var seconds = 0.0
            while seconds < 2, let buffer = output.copyNextSampleBuffer() {
                frames += CMSampleBufferGetNumSamples(buffer)
                let end = CMSampleBufferGetPresentationTimeStamp(buffer) + CMSampleBufferGetDuration(buffer)
                seconds = end.seconds
            }
            reader.cancelReading()
            if let error = reader.error {
                return "error(\(describe(error)))"
            }
            return "\(frames)frames/\((seconds * 10).rounded() / 10)s"
        } catch {
            return "error(\(describe(error)))"
        }
    }

    private static func poll(seconds: Double, until condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return condition()
    }

    private static func fourCC(_ code: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }
        let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return text.allSatisfy { $0.isASCII && !$0.isWhitespace } ? text : String(code)
    }

    private static func describe(_ error: any Error) -> String {
        let ns = error as NSError
        var text = "\(ns.domain) \(ns.code)"
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            text += " <- \(underlying.domain) \(underlying.code)"
        }
        return text
    }
}
