import LiveKit

extension LocalParticipant {
    /// `setMicrophone(enabled:captureOptions:publishOptions:)` without going through Objective-C.
    ///
    /// LiveKit declares `setMicrophone` as an `@objc` async method in an extension, so Swift calls it
    /// with `objc_msgSend` and a completion block bridged back to a continuation. That bridge crashed
    /// the host in `UnsafeContinuation.resume` (a null write in Teleport 0.3.0). Every call here
    /// goes to a method in LiveKit's class bodies, which Swift dispatches directly.
    ///
    /// Same behaviour as `setMicrophone`: an existing microphone track is unmuted or muted; with none,
    /// enabling creates and publishes one, and disabling does nothing.
    @discardableResult
    func setMicrophoneTrack(enabled: Bool, captureOptions: AudioCaptureOptions? = nil,
                            publishOptions: AudioPublishOptions? = nil) async throws -> LocalTrackPublication?
    {
        if let publication = trackPublications.values.first(where: { $0.source == .microphone }) as? LocalTrackPublication {
            if enabled { try await publication.unmute() } else { try await publication.mute() }
            return publication
        }
        guard enabled else { return nil }
        let track = await LocalAudioTrack.createTrack(options: captureOptions)
        return try await publish(audioTrack: track, options: publishOptions)
    }
}
