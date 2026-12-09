import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI rotation lock")
struct TrailRotationLockCommandTests {
    @Test("rotation defaults to status and says who holds the lock")
    func status() async throws {
        let backend = RotationBackend(state: DeviceRotationLockState(automatic: false, changedByTrail: true, lockedTurns: 1))
        let capture = RotationCapture()

        try await TrailCommand.execute(arguments: ["rotation"], environment: backend.environment(capture: capture))
        try await TrailCommand.execute(
            arguments: ["rotation", "status", "--json"],
            environment: backend.environment(capture: capture)
        )

        #expect(backend.calls == ["read:android-device:PIXEL", "read:android-device:PIXEL"])
        #expect(capture.standardOutput.contains("Auto-rotate: off, held at 1 quarter turn; locked by Trail"))
        #expect(capture.standardOutput.contains("`trail rotation auto`"))
        #expect(capture.standardOutput.contains("\"command\":\"rotation.status\""))
        #expect(capture.standardOutput.contains("\"changedByTrail\":true"))
        #expect(capture.standardOutput.contains("\"lockedTurns\":1"))
    }

    @Test("A lock the device already had is not blamed on Trail")
    func deviceLock() {
        #expect(
            rotationLockText(DeviceRotationLockState(automatic: false, changedByTrail: false, lockedTurns: 2))
                == "Auto-rotate: off, held at 2 quarter turns; locked on the device (not by Trail)"
        )
        #expect(
            rotationLockText(DeviceRotationLockState(automatic: true, changedByTrail: false, lockedTurns: nil))
                == "Auto-rotate: on (the sensor decides)"
        )
    }

    @Test("auto and lock set the setting and print what the device read back")
    func autoAndLock() async throws {
        let backend = RotationBackend(state: DeviceRotationLockState(automatic: true, changedByTrail: false, lockedTurns: nil))
        let capture = RotationCapture()

        try await TrailCommand.execute(arguments: ["rotation", "lock"], environment: backend.environment(capture: capture))
        try await TrailCommand.execute(
            arguments: ["rotation", "auto", "--json"],
            environment: backend.environment(capture: capture)
        )

        #expect(backend.calls == ["set:android-device:PIXEL:false", "set:android-device:PIXEL:true"])
        #expect(capture.standardOutput.contains("Auto-rotate off for android-device:PIXEL"))
        #expect(capture.standardOutput.contains("\"command\":\"rotation.auto\""))
    }

    @Test("a device with no rotation lock fails with the daemon's capability error")
    func unavailable() async {
        let backend = RotationBackend(failure: TrailClientError(code: .capabilityUnavailable, message: "No rotation lock."))
        let capture = RotationCapture()
        do {
            try await TrailCommand.execute(
                arguments: ["rotation", "status", "--json"],
                environment: backend.environment(capture: capture)
            )
            Issue.record("Expected a device without a rotation lock to fail")
        } catch {
            // The stable failure envelope is emitted by runCommand.
        }
        #expect(capture.standardOutput.contains("capability_unavailable"))
    }
}

private final class RotationBackend: Sendable {
    private let recordedCalls = Mutex<[String]>([])
    private let state: DeviceRotationLockState
    private let failure: TrailClientError?

    init(state: DeviceRotationLockState = DeviceRotationLockState(automatic: true, changedByTrail: false, lockedTurns: nil), failure: TrailClientError? = nil) {
        self.state = state
        self.failure = failure
    }

    var calls: [String] { recordedCalls.withLock { $0 } }

    func environment(capture: RotationCapture) -> TrailCommandEnvironment {
        let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "corr-rotation")
        let state = state
        let failure = failure
        return TrailCommandEnvironment(
            variables: ["TRAIL_DEVICE": "android-device:PIXEL"],
            daemonStatus: { .stopped },
            ensureDaemon: { throw TrailClientError(code: .internal, message: "unexpected") },
            shutdownDaemon: { throw TrailClientError(code: .internal, message: "unexpected") },
            devices: { rotationDevices() },
            sessions: { throw TrailClientError(code: .internal, message: "unexpected") },
            probeSession: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
            deviceRotationLock: { deviceID in
                self.recordedCalls.withLock { $0.append("read:\(deviceID)") }
                if let failure { throw failure }
                return DeviceRotationLockResult(
                    deviceID: deviceID, sessionID: "session-rotation", generation: 1, state: state, metadata: metadata
                )
            },
            setDeviceRotationLock: { deviceID, automatic in
                self.recordedCalls.withLock { $0.append("set:\(deviceID):\(automatic)") }
                return DeviceRotationLockResult(
                    deviceID: deviceID, sessionID: "session-rotation", generation: 1,
                    state: DeviceRotationLockState(
                        automatic: automatic, changedByTrail: !automatic, lockedTurns: automatic ? nil : 0
                    ),
                    metadata: metadata
                )
            },
            openSessionHold: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
            waitForInterrupt: {},
            writeStandardOutput: { capture.appendStandardOutput($0) },
            writeStandardError: { capture.appendStandardError($0) }
        )
    }
}

private final class RotationCapture: Sendable {
    private struct State: Sendable {
        var standardOutput = ""
        var standardError = ""
    }

    private let state = Mutex(State())
    var standardOutput: String { state.withLock { $0.standardOutput } }

    func appendStandardOutput(_ value: String) {
        state.withLock { $0.standardOutput += value }
    }

    func appendStandardError(_ value: String) {
        state.withLock { $0.standardError += value }
    }
}

private func rotationDevices() -> DeviceList {
    DeviceList(
        devices: [DeviceDescriptor(
            deviceID: "android-device:PIXEL",
            reference: "android-device:PIXEL",
            platform: .android,
            environment: .physical,
            name: "Pixel",
            runtime: "Android 16",
            observedState: .started,
            bootIdentity: "boot-pixel",
            sessionReadiness: .ready,
            diagnostic: nil,
            observedMonotonicNanoseconds: 1
        )],
        diagnostics: [],
        metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr-rotation")
    )
}
