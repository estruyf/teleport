import LiveKit

/// `setMicrophone(enabled:captureOptions:publishOptions:)` without going through Objective-C.
///
/// LiveKit declares `setMicrophone` as an `@objc` async method in an extension, so Swift calls it
/// with `objc_msgSend` and a completion block bridged back to a continuation. That bridge crashed
/// the host in `UnsafeContinuation.resume` (Teleport 0.3.0).
///
/// Deliberately not an extension method: `LocalParticipant` is `@objcMembers`, which makes methods
/// added in an extension `@objc` too, and 0.3.1's `setMicrophoneTrack` crashed in exactly the same
/// bridge. A free function can't be exposed to Objective-C. Every LiveKit call in here is to a
/// method in its class bodies, which Swift dispatches directly.
enum AudioPublishing {
    /// Same behaviour as `setMicrophone`: an existing microphone track is unmuted or muted; with none,
    /// enabling creates and publishes one, and disabling does nothing.
    @discardableResult
    static func setMicrophone(_ enabled: Bool, on participant: LocalParticipant, captureOptions: AudioCaptureOptions? = nil,
                              publishOptions: AudioPublishOptions? = nil) async throws -> LocalTrackPublication?
    {
        if let publication = participant.trackPublications.values.first(where: { $0.source == .microphone }) as? LocalTrackPublication {
            if enabled { try await publication.unmute() } else { try await publication.mute() }
            return publication
        }
        guard enabled else { return nil }
        let track = await LocalAudioTrack.createTrack(options: captureOptions)
        return try await participant.publish(audioTrack: track, options: publishOptions)
    }
}
