import TrailRuntime

/// A passive background companion bound to the Session generations of one device namespace.
///
/// While a device in `namespace` is started, the daemon runs `runCompanion(generations:)` with the
/// Runtime's passive `sessionGenerations(deviceID:)` stream. Companions must never open, keep, or
/// extend a Session: they act only through the `PassiveSessionAccess` handed out on `.ready` and
/// end when `.ending` arrives or their task is cancelled.
public protocol SessionGenerationCompanion: Sendable {
    var namespace: DeviceNamespace { get }

    func runCompanion(generations: AsyncStream<SessionGenerationEvent>) async
}
