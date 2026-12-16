#if canImport(AVFoundation)
import Foundation
import TrailRuntime
import TrailScreenRecording

/// Screen video of an Android Session from its shared screen stream hub, the one rule for the physical device
/// and the Emulator: the hub's encoded H.264 packets go to an `EncodedScreenVideoRecorder` (no second capture,
/// no re-encode). Both producers (scrcpy, the Emulator's gRPC mirror) emit upright frames in the encoded video's
/// own geometry, so the recorder turns nothing. The sound is each provider's own source, attached to the
/// recorder's `audioSink`.
package enum AndroidScreenVideoRecording {
    /// A recording drains its subscription faster than a mirror does; the mailbox keeps a few seconds of
    /// chunks, bounded in count and bytes, while the writer starts up.
    package static let mailboxChunks = 64
    package static let mailboxBytes = 8 * 1_024 * 1_024

    /// The recording's own subscription to the hub, with the deeper mailbox.
    package static func openSubscription(
        hub: any AndroidScreenStreamHubbing,
        geometry: ScreenGeometry
    ) throws -> any PlatformScreenStreamSubscription {
        try hub.openScreenStream(
            geometry: geometry,
            maximumChunks: mailboxChunks,
            maximumBytes: mailboxBytes
        )
    }

    /// Starts the recorder on `subscription`. `onDetach` runs on a normal stop, an unexpected end and a failed
    /// start (a provider's sound source stops there). The recording is held open when its Session or stream ends,
    /// and `continuing` goes on with one held that way: an Android Session is replaced whenever its Runner fails,
    /// with the device still there.
    package static func startRecorder(
        directory: URL,
        subscription: any PlatformScreenStreamSubscription,
        clock: any RuntimeClock,
        sound: Bool,
        continuing: (any ScreenVideoContinuation)?,
        onDetach: @escaping @Sendable () async -> Void
    ) async throws -> EncodedScreenVideoRecorder {
        try await EncodedScreenVideoRecorder.start(
            directory: directory,
            subscription: subscription,
            uprightQuarterTurns: { _ in 0 },
            clock: clock,
            sound: sound,
            continuable: true,
            continuing: continuing,
            onDetach: onDetach
        )
    }
}
#endif
