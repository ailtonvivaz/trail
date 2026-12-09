import Foundation
import Synchronization
import TrailLogging
import TrailRuntime
import TrailAPITypes

extension ObservationTopicRegistry {
    /// `screenGate` (device, state): what on screen stands between the user and the app right now,
    /// in one value. `protectedScreen` (a secure window, the lock screen's credential entry, a
    /// credential confirmation), `deviceLock` (the lock holding the Session back) and
    /// `biometricPrompt` (a face or fingerprint sheet) are its parts, each a reading of the finite
    /// read its REST route does, each with its own source; the topic sends the whole object when
    /// any part changes. Each read runs under a finite lease the daemon's own observer owns and
    /// releases at once: the observation never takes the device over, starts it or starts a
    /// Runner (the probe's owner does not drive the Runner, as the Desktop's does not).
    static func screenTopics(application: DaemonApplication) -> [ObservationTopicDescriptor] {
        [
            compositeDeviceTopic(
                name: screenGateTopicName,
                parts: [
                    ("biometricPrompt", biometricPromptTopic(application: application)),
                    ("deviceLock", deviceLockTopic(application: application)),
                    ("protectedScreen", protectedScreenTopic(application: application)),
                ]
            ),
        ]
    }

    static let screenGateTopicName = "screenGate"

    /// `POST /v0/protected-screens`. On the Android Emulator (`dumpsys window`, the only platform
    /// with a reader) it is read when the screen may have changed: a protected window, the
    /// keyguard or the bouncer coming up is a window change the Runner pushes; 5 s safety, 1 s while
    /// the Runner is down (a locked device). A physical Android device is read on its lock change
    /// signal and on the same window change (30 s safety). The iOS Simulator has no protected screen reader: its answer is a constant, read once per
    /// subscription and never on a timer.
    private static func protectedScreenTopic(application: DaemonApplication) -> ObservationTopicDescriptor {
        screenTreeTopic(
            name: "protectedScreen",
            interval: .seconds(30),
            // A physical device's keyguard and unlock come on its lock change signal (the Runner
            // pushes the screen on/off and user-present broadcasts, the Session re-reads the
            // keyguard); the 30 s read is only a net for a secure app window.
            signaledSafetyInterval: .seconds(30),
            // A locked Android Emulator has no Runner, so no screen signal: the keyguard, the
            // bouncer and the unlock are read every second until the Runner (and its signal) is
            // back.
            unsignaledInterval: ObservationPollExceptions.androidLockedRunner.interval,
            signaledOn: [.androidEmulator, .androidDevice],
            constantOn: [.iOSSimulator],
            pollException: ObservationPollExceptions.androidLockedRunner,
            signalOperation: "device.protected-screen.observe-changes",
            signals: { deviceID, owner in
                switch deviceID.namespace {
                case .iOSDevice:
                    return try await application.observeDeviceLockChanges(deviceID: deviceID, owner: owner)
                case .androidDevice:
                    // The credential entry coming up over the clock lock screen is no lock change
                    // (no broadcast): it is a window change, which the Runner pushes. Without that
                    // signal the mirror stayed black with no notice until the 30 s read (moto g54). The lock signal alone still serves when the Runner is down.
                    let lock = try await application.observeDeviceLockChanges(deviceID: deviceID, owner: owner)
                    do {
                        let content = try await application.observeScreenContentChanges(
                            deviceID: deviceID, owner: owner
                        )
                        return Self.merging(lock, content)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        TrailLogger(.daemon, "observation-screen").debug(
                            "Protected screen follows the lock signal only; no screen change signal",
                            ["error.type": .type(of: error)]
                        )
                        return lock
                    }
                case .androidEmulator, .iOSSimulator:
                    return try await application.observeScreenContentChanges(deviceID: deviceID, owner: owner)
                }
            },
            recoveries: { application.deviceAvailabilityChanges() }
        ) { (deviceID: DeviceID, _: ObservationKey) async throws -> Components.Schemas.ProtectedScreenResponse in
            let observation = try await application.getProtectedScreen(
                deviceID: deviceID,
                owner: try Self.screenObserverOwner(
                    operation: "device.protected-screen.read",
                    correlationID: "observation-protected-screen"
                )
            )
            return try DaemonWireMapper.protectedScreen(
                observation,
                correlationID: Self.screenPayloadCorrelationID,
                protocolVersion: .current
            )
        }
    }

    /// One signal out of two: either source wakes the reader; it ends when both ended or the
    /// consumer left.
    static func merging(_ first: AsyncStream<Void>, _ second: AsyncStream<Void>) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let relay = Task {
            await withTaskGroup(of: Void.self) { group in
                for source in [first, second] {
                    group.addTask {
                        for await _ in source { continuation.yield() }
                    }
                }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in relay.cancel() }
        return stream
    }

    static let deviceLockTopicName = "deviceLock"

    /// How long the `deviceLock` topic of a physical device goes without a read when no lock
    /// change signal comes: the signal is the source, this read only a net.
    static let physicalDeviceLockSafetyInterval: Duration = .seconds(30)

    /// `POST /v0/session-probes` (the lock state of a device whose lock holds its Session back).
    /// The Android Emulator is read on the Runner's screen change signal (5 s safety), and every
    /// second while the Runner is down, which is what a locked device looks like. A physical
    /// device (iOS or Android) is read on its own lock change signal
    /// (`DeviceLockChangeObserving`, 30 s safety). The iOS Simulator reports no lock: its constant
    /// answer is read once per subscription and never on a timer.
    ///
    /// Every probe measures its own round trip and holds its own finite lease, so two probes of an
    /// unchanged device never encode alike; `DeviceLockObservationMemory` answers the value
    /// already emitted for those, so an unchanged device emits nothing.
    private static func deviceLockTopic(application: DaemonApplication) -> ObservationTopicDescriptor {
        deviceLockTopic(
            signals: { deviceID, owner in
                switch deviceID.namespace {
                case .iOSDevice, .androidDevice:
                    try await application.observeDeviceLockChanges(deviceID: deviceID, owner: owner)
                case .androidEmulator, .iOSSimulator:
                    try await application.observeScreenContentChanges(deviceID: deviceID, owner: owner)
                }
            },
            recoveries: { application.deviceAvailabilityChanges() },
            read: { deviceID in
                let probe = try await application.probeSession(
                    deviceID: deviceID,
                    owner: try Self.screenObserverOwner(
                        operation: "session.probe",
                        correlationID: "observation-device-lock"
                    )
                )
                return DaemonWireMapper.probe(
                    probe,
                    correlationID: Self.screenPayloadCorrelationID,
                    protocolVersion: .current
                )
            }
        )
    }

    /// `deviceLockTopic(application:)` with the signal per namespace, the recoveries and the
    /// probe read injected, so the topic is testable without a device.
    static func deviceLockTopic(
        signals: @escaping @Sendable (DeviceID, SessionOwnerRequest) async throws -> AsyncStream<Void>,
        recoveries: @escaping @Sendable () -> AsyncStream<Void>,
        read: @escaping @Sendable (DeviceID) async throws -> Components.Schemas.SessionProbeResponse
    ) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: deviceLockTopicName,
            topicClass: .state,
            scope: .device,
        ) { key, client in
            // One memory per shared observation (per device): never shared between devices.
            let memory = DeviceLockObservationMemory()
            let physical = key.deviceID?.namespace.environment == .physical
            return try await Self.screenTreeTopic(
                name: Self.deviceLockTopicName,
                interval: .seconds(30),
                signaledSafetyInterval: physical ? Self.physicalDeviceLockSafetyInterval : screenTreeSafetyInterval,
                // Only the Emulator's lock takes the Runner (the signal's source) down.
                unsignaledInterval: physical ? nil : ObservationPollExceptions.androidLockedRunner.interval,
                signaledOn: [.androidEmulator, .iOSDevice, .androidDevice],
                constantOn: [.iOSSimulator],
                pollException: ObservationPollExceptions.androidLockedRunner,
                signalOperation: "session.probe.observe-changes",
                signals: signals,
                recoveries: recoveries
            ) { (deviceID: DeviceID, _: ObservationKey) async throws -> Components.Schemas.SessionProbeResponse in
                memory.settle(try await read(deviceID))
            }.makeFeed(key, client)
        }
    }

    /// `POST /v0/biometrics/prompt`, read when the screen may have changed (the sheet is drawn):
    /// the Runner's push on the Android Emulator (1 s while the Runner is down), framebuffer
    /// redraws on the iOS Simulator; never faster than 350 ms apart, 5 s safety.
    private static func biometricPromptTopic(application: DaemonApplication) -> ObservationTopicDescriptor {
        screenTreeTopic(
            name: "biometricPrompt",
            interval: .milliseconds(350),
            unsignaledInterval: ObservationPollExceptions.androidLockedRunner.interval,
            signaledReadSpacing: .milliseconds(350),
            pollException: ObservationPollExceptions.androidLockedRunner,
            application: application,
            signalOperation: "tools.biometrics.detect-prompt.observe-changes"
        ) { (deviceID: DeviceID, _: ObservationKey) async throws -> Components.Schemas.BiometricPromptResponse in
            let result = try await application.detectBiometricPrompt(
                deviceID: deviceID,
                owner: try Self.screenObserverOwner(
                    operation: "tools.biometrics.detect-prompt",
                    correlationID: "observation-biometric-prompt"
                )
            )
            return try DaemonWireMapper.biometricPrompt(
                result,
                correlationID: Self.screenPayloadCorrelationID,
                protocolVersion: .current
            )
        }
    }

    private static let screenPayloadCorrelationID = "observation"

    /// The daemon's observer owns the finite lease of every read, as for `applicationContext`: the
    /// hub key has no client, so no read hangs on a client that already left.
    private static func screenObserverOwner(
        operation: String,
        correlationID: String
    ) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .daemon,
            clientInstanceID: observerClientInstanceID,
            operation: operation,
            correlationID: correlationID
        )
    }
}

/// The last device lock value one shared observation emitted.
///
/// A probe carries per-read measurements: its round trip, the response metadata, the Session's
/// idle timestamp, and the daemon observer's own finite leases (the probe's and those of the
/// other observation reads running beside it), each with a fresh owner id and acquisition time.
/// When everything else is equal the read answers the value already emitted, so the poll drops it
/// and the hub never re-sends it: subscribers see a change of lock state, Session or of any other
/// client's ownership, never a new measurement of the same device.
final class DeviceLockObservationMemory: Sendable {
    private let last = Mutex<Components.Schemas.SessionProbeResponse?>(nil)
    private let observerClientInstanceID: String

    init(observerClientInstanceID: String = ObservationTopicRegistry.observerClientInstanceID) {
        self.observerClientInstanceID = observerClientInstanceID
    }

    func settle(_ next: Components.Schemas.SessionProbeResponse) -> Components.Schemas.SessionProbeResponse {
        last.withLock { last in
            if let previous = last, sameDevice(previous, next) { return previous }
            last = next
            return next
        }
    }

    private func sameDevice(
        _ lhs: Components.Schemas.SessionProbeResponse,
        _ rhs: Components.Schemas.SessionProbeResponse
    ) -> Bool {
        lhs.released == rhs.released
            && lhs.deviceLock == rhs.deviceLock
            && sameSession(lhs.session, rhs.session)
    }

    private func sameSession(
        _ lhs: Components.Schemas.SessionSnapshot,
        _ rhs: Components.Schemas.SessionSnapshot
    ) -> Bool {
        let lhsObserverOwners = observerOwnerIDs(lhs)
        let rhsObserverOwners = observerOwnerIDs(rhs)
        return lhs.deviceId == rhs.deviceId
            && lhs.sessionId == rhs.sessionId
            && lhs.daemonBootId == rhs.daemonBootId
            && lhs.generation == rhs.generation
            && lhs.bootIdentity == rhs.bootIdentity
            && lhs.state == rhs.state
            && lhs.readiness == rhs.readiness
            && lhs.health == rhs.health
            && lhs.createdMonotonicNanoseconds == rhs.createdMonotonicNanoseconds
            && lhs.lastFailure == rhs.lastFailure
            && lhs.staleReleaseCount == rhs.staleReleaseCount
            && lhs.owners.filter { !lhsObserverOwners.contains($0.ownerId) }
                == rhs.owners.filter { !rhsObserverOwners.contains($0.ownerId) }
            && lhs.claims.filter { !lhsObserverOwners.contains($0.ownerId) }
                == rhs.claims.filter { !rhsObserverOwners.contains($0.ownerId) }
            // Each observer lease adds one reference; the rest is everybody else's.
            && lhs.refcount - lhsObserverOwners.count == rhs.refcount - rhsObserverOwners.count
    }

    /// The daemon observer's own leases: finite, one per read, never somebody else's ownership.
    private func observerOwnerIDs(_ session: Components.Schemas.SessionSnapshot) -> Set<String> {
        Set(session.owners.filter { $0.clientInstanceId == observerClientInstanceID }.map(\.ownerId))
    }
}
