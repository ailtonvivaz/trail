import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI Location")
struct TrailLocationCommandTests {
    @Test("Location set and clear use shared device selection and typed arguments")
    func setAndClear() async throws {
        let backend = LocationCommandBackend()
        let capture = LocationCommandCapture()

        try await TrailCommand.execute(
            arguments: [
                "location", "set", "--latitude", "-23.55052",
                "--longitude", "-46.633308",
            ],
            environment: backend.environment(capture: capture)
        )
        try await TrailCommand.execute(
            arguments: ["location", "clear", "--json"],
            environment: backend.environment(capture: capture)
        )

        #expect(backend.calls == [
            "set:ios-simulator:LOCATION:-23.55052,-46.633308",
            "clear:ios-simulator:LOCATION",
        ])
        #expect(capture.standardOutput.contains("Location set to -23.55052,-46.633308"))
        #expect(capture.standardOutput.contains("\"command\":\"location clear\""))
        #expect(capture.standardError.isEmpty)
    }

    @Test("--confirm reaches the set call as the call confirmation; without it the call is unconfirmed")
    func locationSetPassesConfirm() async throws {
        let backend = LocationCommandBackend()
        let capture = LocationCommandCapture()
        let base = ["location", "set", "--latitude", "-23.55052", "--longitude", "-46.633308"]

        try await TrailCommand.execute(arguments: base, environment: backend.environment(capture: capture))
        try await TrailCommand.execute(
            arguments: base + ["--confirm"],
            environment: backend.environment(capture: capture)
        )

        #expect(backend.confirmations == [false, true])
    }

    @Test("Invalid coordinates fail before device discovery")
    func rejectsInvalidCoordinates() async {
        let backend = LocationCommandBackend()
        let capture = LocationCommandCapture()

        do {
            try await TrailCommand.execute(
                arguments: [
                    "location", "set", "--latitude", "91",
                    "--longitude", "0", "--json",
                ],
                environment: backend.environment(capture: capture)
            )
            Issue.record("Expected invalid coordinates")
        } catch {
            // The stable failure envelope is emitted by runCommand.
        }

        #expect(backend.calls.isEmpty)
        #expect(capture.standardOutput.contains("invalid_argument"))
    }
}

private final class LocationCommandBackend: Sendable {
    private let recordedCalls = Mutex<[String]>([])

    var calls: [String] { recordedCalls.withLock { $0 } }
    private let recordedConfirmations = Mutex<[Bool]>([])
    var confirmations: [Bool] { recordedConfirmations.withLock { $0 } }

    func environment(capture: LocationCommandCapture) -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            variables: ["TRAIL_DEVICE": "ios-simulator:LOCATION"],
            daemonStatus: { .stopped },
            ensureDaemon: { throw locationUnexpectedOperation() },
            shutdownDaemon: { throw locationUnexpectedOperation() },
            devices: {
                self.recordedCalls.withLock { $0.append("devices") }
                return locationDevices()
            },
            sessions: { throw locationUnexpectedOperation() },
            probeSession: { _ in throw locationUnexpectedOperation() },
            setLocation: { deviceID, latitude, longitude, _ in
                self.recordedConfirmations.withLock { $0.append(TrailCallConfirmation.isConfirmed) }
                self.recordedCalls.withLock {
                    $0.append("set:\(deviceID):\(latitude),\(longitude)")
                }
                return locationResult(
                    deviceID: deviceID,
                    mutation: .set,
                    coordinates: try LocationCoordinates(
                        latitude: latitude,
                        longitude: longitude
                    )
                )
            },
            clearLocation: { deviceID in
                self.recordedCalls.withLock { $0.append("clear:\(deviceID)") }
                return locationResult(
                    deviceID: deviceID,
                    mutation: .clear,
                    coordinates: nil
                )
            },
            openSessionHold: { _ in throw locationUnexpectedOperation() },
            waitForInterrupt: {},
            writeStandardOutput: { capture.appendStandardOutput($0) },
            writeStandardError: { capture.appendStandardError($0) }
        )
    }
}

private final class LocationCommandCapture: Sendable {
    private struct State: Sendable {
        var standardOutput = ""
        var standardError = ""
    }

    private let state = Mutex(State())
    var standardOutput: String { state.withLock { $0.standardOutput } }
    var standardError: String { state.withLock { $0.standardError } }

    func appendStandardOutput(_ value: String) {
        state.withLock { $0.standardOutput += value }
    }

    func appendStandardError(_ value: String) {
        state.withLock { $0.standardError += value }
    }
}

private func locationDevices() -> DeviceList {
    DeviceList(
        devices: [DeviceDescriptor(
            deviceID: "ios-simulator:LOCATION",
            reference: "ios-simulator:LOCATION",
            platform: .ios,
            environment: .simulator,
            name: "Location Simulator",
            runtime: "iOS 27.2",
            observedState: .started,
            bootIdentity: "boot-location",
            sessionReadiness: .ready,
            diagnostic: nil,
            observedMonotonicNanoseconds: 1
        )],
        diagnostics: [],
        metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr-location")
    )
}

private func locationResult(
    deviceID: String,
    mutation: LocationMutation,
    coordinates: LocationCoordinates?
) -> LocationMutationResult {
    LocationMutationResult(
        deviceID: deviceID,
        sessionID: "session-location",
        generation: 1,
        mutation: mutation,
        coordinates: coordinates,
        metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr-location")
    )
}

private func locationUnexpectedOperation() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected Location CLI test operation.")
}
