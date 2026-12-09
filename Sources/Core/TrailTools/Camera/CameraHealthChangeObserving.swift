import TrailRuntime

/// A Camera provider whose host-side producer tells when its health changed on its own (a Mac
/// camera unplugged, a capture session that failed or stopped, a video that can no longer be
/// decoded), so the `camera` topic follows a producer that dies between operations without
/// reading the device on a timer.
///
/// Optional: a provider without it (Android, whose Camera source lives inside the emulator and
/// has no host-side producer) leaves the topic to its lifecycle operations and to each observer's
/// first read.
public protocol CameraHealthChangeObserving: CameraToolProvider {
    /// The producer's health each time it may have changed on its own, until the stream is
    /// dropped or its consumer is cancelled, which releases whatever the provider holds for it.
    /// Each element is what a health read would report, built without a device round trip (no
    /// guest hook probe) and without taking a Camera lifecycle slot. Equal elements may repeat.
    func cameraHealthChanges(
        for context: ToolSessionContext
    ) async throws -> AsyncStream<CameraRuntimeHealthPayload>
}

public extension TrailToolbox {
    /// Opens the provider's producer health events for the Session behind `access`. A provider
    /// without them answers `capability_unavailable`. The caller keeps that Session's lease while
    /// it consumes the stream; each result carries the Session's identity.
    func observeCameraHealthChanges(
        using access: DeviceSessionAccess
    ) async throws -> AsyncStream<CameraRuntimeHealthResult> {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try provider(for: context)
        guard let observing = provider as? any CameraHealthChangeObserving else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not signal Camera producer health changes.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "capability", value: ToolCapabilityID.camera.rawValue),
                    .init(key: "operation", value: "observe-health"),
                ]
            )
        }
        let payloads = try await observing.cameraHealthChanges(for: context)
        let deviceID = context.deviceID
        let sessionID = context.sessionID
        let generation = context.generation
        let (results, continuation) = AsyncStream<CameraRuntimeHealthResult>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let relay = Task {
            for await payload in payloads {
                continuation.yield(CameraRuntimeHealthResult(
                    deviceID: deviceID,
                    sessionID: sessionID,
                    generation: generation,
                    healthy: payload.healthy,
                    runtime: payload.runtime
                ))
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in relay.cancel() }
        return results
    }
}
