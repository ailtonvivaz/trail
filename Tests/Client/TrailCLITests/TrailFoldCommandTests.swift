import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI fold")
struct TrailFoldCommandTests {
    @Test("fold defaults to status; set takes a posture or an angle with a sweep")
    func statusAndSet() async throws {
        let backend = FoldCommandBackend()
        let capture = FoldCommandCapture()

        try await TrailCommand.execute(
            arguments: ["fold"],
            environment: backend.environment(capture: capture)
        )
        try await TrailCommand.execute(
            arguments: ["fold", "set", "unfolded"],
            environment: backend.environment(capture: capture)
        )
        try await TrailCommand.execute(
            arguments: ["fold", "set", "--angle", "95", "--sweep-ms", "0", "--json"],
            environment: backend.environment(capture: capture)
        )

        #expect(backend.calls == [
            "status:ios-simulator:DUO",
            "set:ios-simulator:DUO:posture(TrailClient.DevicePosture.unfolded):held=nil:nil",
            "set:ios-simulator:DUO:angle(95.0):held=nil:0",
        ])
        #expect(capture.standardOutput.contains("Posture: folded"))
        #expect(capture.standardOutput.contains("Hinge: 0.0°"))
        #expect(capture.standardOutput.contains("After:\nPosture: unfolded"))
        #expect(capture.standardOutput.contains("\"command\":\"fold.set\""))
    }

    @Test("set refuses an ambiguous target before reaching the device")
    func rejectsAmbiguousTarget() async {
        let backend = FoldCommandBackend()
        let capture = FoldCommandCapture()
        do {
            try await TrailCommand.execute(
                arguments: ["fold", "set", "folded", "--angle", "10", "--json"],
                environment: backend.environment(capture: capture)
            )
            Issue.record("Expected an ambiguous fold target to fail")
        } catch {
            // The stable failure envelope is emitted by runCommand.
        }
        #expect(backend.calls.isEmpty)
        #expect(capture.standardOutput.contains("invalid_argument"))
    }

    @Test("set takes a named pose and an orientation, and status shows both")
    func pose() async throws {
        let backend = FoldCommandBackend()
        let capture = FoldCommandCapture()
        try await TrailCommand.execute(
            arguments: ["fold", "set", "--pose", "laptop", "--sweep-ms", "400"],
            environment: backend.environment(capture: capture)
        )
        try await TrailCommand.execute(
            arguments: ["fold", "set", "--pose", "open", "--orientation", "landscapeLeft", "--json"],
            environment: backend.environment(capture: capture)
        )
        #expect(backend.calls == [
            "set:ios-simulator:DUO:pose(TrailClient.DevicePose.laptop):held=nil:400",
            "set:ios-simulator:DUO:pose(TrailClient.DevicePose.open):held=landscapeLeft:nil",
        ])
        #expect(capture.standardOutput.contains("Pose laptop for ios-simulator:DUO"))
        #expect(capture.standardOutput.contains("After:\nPosture: unfolded\nHinge: 110.0°\nOrientation: landscapeLeft\nPose: laptop"))
        #expect(capture.standardOutput.contains("Before:\nPosture: folded\nHinge: 0.0°\nOrientation: unknown\nPose: closed"))
        #expect(capture.standardOutput.contains("\"command\":\"fold.set\""))
    }

    @Test("set holds a posture or an angle in an orientation too")
    func orientationWithPosture() async throws {
        let backend = FoldCommandBackend()
        let capture = FoldCommandCapture()
        try await TrailCommand.execute(
            arguments: ["fold", "set", "unfolded", "--orientation", "portraitUpsideDown"],
            environment: backend.environment(capture: capture)
        )
        #expect(backend.calls == [
            "set:ios-simulator:DUO:posture(TrailClient.DevicePosture.unfolded):held=portraitUpsideDown:nil",
        ])
    }

    @Test("set refuses a pose with a posture or an angle before reaching the device")
    func rejectsPoseWithAnotherTarget() async {
        for arguments in [
            ["fold", "set", "unfolded", "--pose", "open", "--json"],
            ["fold", "set", "--pose", "book", "--angle", "120", "--json"],
            ["fold", "set", "--orientation", "portrait", "--json"],
        ] {
            let backend = FoldCommandBackend()
            let capture = FoldCommandCapture()
            do {
                try await TrailCommand.execute(arguments: arguments, environment: backend.environment(capture: capture))
                Issue.record("Expected \(arguments) to fail")
            } catch {
                // The stable failure envelope is emitted by runCommand.
            }
            #expect(backend.calls.isEmpty)
            #expect(capture.standardOutput.contains("invalid_argument"))
        }
    }

    @Test("set refuses an unknown pose or orientation before reaching the device")
    func rejectsUnknownPose() async {
        for arguments in [
            ["fold", "set", "--pose", "openWide", "--json"],
            ["fold", "set", "--pose", "open", "--orientation", "faceUp", "--json"],
            ["fold", "pose", "open", "--json"],
        ] {
            let backend = FoldCommandBackend()
            let capture = FoldCommandCapture()
            do {
                try await TrailCommand.execute(arguments: arguments, environment: backend.environment(capture: capture))
                Issue.record("Expected \(arguments) to fail")
            } catch {
                // ArgumentParser rejects the value before the command runs.
            }
            #expect(backend.calls.isEmpty)
        }
    }
}

private final class FoldCommandBackend: Sendable {
    private let recordedCalls = Mutex<[String]>([])

    var calls: [String] { recordedCalls.withLock { $0 } }

    func environment(capture: FoldCommandCapture) -> TrailCommandEnvironment {
        let folded = DeviceFoldState(
            posture: .folded, hingeAngleDegrees: 0, displayIdentifier: 1, panelCount: 2,
            pose: .closed, supportedPoses: DevicePose.allCases
        )
        let unfolded = DeviceFoldState(
            posture: .unfolded, hingeAngleDegrees: 110, displayIdentifier: 3, panelCount: 2,
            orientation: .landscapeLeft, pose: .laptop, supportedPoses: DevicePose.allCases
        )
        let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "corr-fold")
        return TrailCommandEnvironment(
            variables: ["TRAIL_DEVICE": "ios-simulator:DUO"],
            daemonStatus: { .stopped },
            ensureDaemon: { throw foldUnexpectedOperation() },
            shutdownDaemon: { throw foldUnexpectedOperation() },
            devices: { foldDevices() },
            sessions: { throw foldUnexpectedOperation() },
            probeSession: { _ in throw foldUnexpectedOperation() },
            deviceFold: { deviceID in
                self.recordedCalls.withLock { $0.append("status:\(deviceID)") }
                return DeviceFoldResult(
                    deviceID: deviceID, sessionID: "session-fold", generation: 1,
                    state: folded, metadata: metadata
                )
            },
            changeDeviceFold: { deviceID, target, orientation, sweep in
                self.recordedCalls.withLock {
                    $0.append(
                        "set:\(deviceID):\(target):held=\(orientation?.rawValue ?? "nil"):\(sweep.map(String.init) ?? "nil")"
                    )
                }
                return DeviceFoldChangeResult(
                    deviceID: deviceID, sessionID: "session-fold", generation: 1, sequence: 1,
                    before: folded, after: unfolded,
                    durationMilliseconds: 1_500, metadata: metadata
                )
            },
            openSessionHold: { _ in throw foldUnexpectedOperation() },
            waitForInterrupt: {},
            writeStandardOutput: { capture.appendStandardOutput($0) },
            writeStandardError: { capture.appendStandardError($0) }
        )
    }
}

private final class FoldCommandCapture: Sendable {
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

private func foldDevices() -> DeviceList {
    DeviceList(
        devices: [DeviceDescriptor(
            deviceID: "ios-simulator:DUO",
            reference: "ios-simulator:DUO",
            platform: .ios,
            environment: .simulator,
            name: "iPhone Duo",
            runtime: "iOS 27.2",
            observedState: .started,
            bootIdentity: "boot-duo",
            sessionReadiness: .ready,
            diagnostic: nil,
            observedMonotonicNanoseconds: 1
        )],
        diagnostics: [],
        metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr-fold")
    )
}

private func foldUnexpectedOperation() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected fold CLI test operation.")
}
