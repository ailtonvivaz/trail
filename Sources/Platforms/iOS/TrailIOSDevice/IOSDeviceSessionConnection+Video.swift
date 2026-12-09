import Foundation
import TrailRuntime
import TrailScreenRecording

/// Screen video recording of a physical iPhone (`ScreenVideoConnection`): subscribes to the
/// generation's HEVC `IOSDeviceScreenStreamHub` and muxes its AVCC access units straight into
/// fragmented MP4 segments without decoding or re-encoding.
///
/// - With the mirror already open, shares the existing device media stream without interrupting
///   the mirror.
/// - With no mirror open, lazily opens the device media stream and confirms `stop_media_stream`
///   immediately on stop (`closeStreamIfIdleNow`) so the iPhone microphone is released at once.
/// - With `request.sound` on iOS 27+, adds the device's sound to the same device stream for the recording's
///   length (`IOSDeviceAudioSource`); iOS 26 or earlier records `.unavailable(.ios26OrEarlier)`.
/// - Follows `IOSDeviceOrientationWatch` during recording so landscape/portrait turns reach
///   `timeline.jsonl` even when no Desktop mirror is open.
extension IOSDeviceSessionConnection: ScreenVideoConnection {
    private static let videoMailboxChunks = 64
    private static let videoMailboxBytes = 8 * 1_024 * 1_024

    public func startScreenVideo(_ request: ScreenVideoRequest) async throws -> any PlatformScreenVideoRecording {
        guard teardown.withLock({ $0 == nil }) else {
            throw notReady("The physical device session is closed.", reason: "session_closed")
        }
        let initialGeometry = try await screenGeometry()
        let subscription = try await screenStream.openScreenStream(
            maximumChunks: Self.videoMailboxChunks,
            maximumBytes: Self.videoMailboxBytes
        )
        let screenStream = self.screenStream
        let framesAreUpright = screenStream.framesAreUpright
        let orientationStream = makeOrientationGeometryStream()
        // Sound (D5): only the DisplayService stream (iOS 27+) carries it; it joins the device stream the
        // subscription above opened or shares (R1: the video is not restarted). Opened now, so the sound's setup
        // overlaps the video's wait for its first keyframe.
        var audioSource: IOSDeviceAudioSource?
        var soundUnavailable: ScreenVideoSoundUnavailableReason?
        if request.sound {
            if screenStream.carriesDeviceAudio {
                audioSource = IOSDeviceAudioSource(screenStream: screenStream, deviceID: udid)
            } else {
                soundUnavailable = .ios26OrEarlier
            }
        }
        let source = audioSource
        source?.begin()

        let recorder: EncodedScreenVideoRecorder
        do {
            recorder = try await EncodedScreenVideoRecorder.start(
                directory: request.directory,
                subscription: subscription,
                initialGeometry: initialGeometry,
                geometryUpdates: orientationStream,
                // DisplayService streams the portrait panel's native buffer; with the interface drawn sideways the
                // geometry carries the quarter turns that bring it upright. CMIO (iOS 26) delivers upright frames.
                uprightQuarterTurns: { geometry in framesAreUpright ? 0 : (geometry.display?.contentRotation ?? 0) },
                clock: clock,
                sound: request.sound,
                onDetach: {
                    // The sound first, by name (R2: the microphone is held only while recording); then confirm
                    // `stop_media_stream` immediately if no mirror subscriber remains, freeing the iPhone
                    // microphone without waiting for the hub's idle linger.
                    await source?.stop()
                    await screenStream.closeStreamIfIdleNow()
                }
            )
        } catch {
            // The recorder's own detach runs on a failed start; this covers a failure before it got that far.
            await source?.stop()
            throw error
        }
        if let sink = recorder.audioSink {
            if let soundUnavailable {
                sink.abandon(reason: soundUnavailable)
            } else {
                source?.attach(sink)
            }
        }
        return recorder
    }

    private func makeOrientationGeometryStream() -> AsyncStream<ScreenGeometry> {
        let orientationChanges = orientationWatch.changes()
        return AsyncStream<ScreenGeometry>(bufferingPolicy: .bufferingNewest(4)) { continuation in
            let task = Task { [weak self] in
                for await _ in orientationChanges {
                    guard let self, !Task.isCancelled else { break }
                    do {
                        continuation.yield(try await self.screenGeometry())
                    } catch {
                        Self.logger.debug(
                            "physical device orientation read for video timeline failed",
                            ["device": .id(self.udid), "error.type": .type(of: error), "error": .error(error)]
                        )
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }
}
