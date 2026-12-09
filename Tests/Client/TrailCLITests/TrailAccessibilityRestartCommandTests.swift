import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI accessibility restart-service", .timeLimit(.minutes(1)))
struct TrailAccessibilityRestartCommandTests {
    @Test("without --confirm the daemon's refusal prints the effect and the --confirm hint, and nothing ran")
    func refusedWithoutConfirm() async {
        let backend = RestartBackend()
        let capture = RestartCapture()
        do {
            try await TrailCommand.execute(
                arguments: ["accessibility", "restart-service"],
                environment: backend.environment(capture: capture)
            )
            Issue.record("Expected confirmation_required")
        } catch {}
        #expect(backend.observed == [RestartCall(deviceID: "ios-device:PHONE", confirmed: false)])
        #expect(capture.standardError.contains("error [confirmation_required]"))
        #expect(capture.standardError.contains("effect: accessibility.service.restart"))
        #expect(capture.standardError.contains("--confirm"))
    }

    @Test("--confirm runs the restart with the confirmation set and prints what came of it")
    func confirmedRestart() async throws {
        let backend = RestartBackend()
        let capture = RestartCapture()
        try await TrailCommand.execute(
            arguments: ["accessibility", "restart-service", "--confirm"],
            environment: backend.environment(capture: capture)
        )
        #expect(backend.observed == [RestartCall(deviceID: "ios-device:PHONE", confirmed: true)])
        #expect(capture.standardOutput.contains("answering again after 1200 ms"))
    }

    @Test("--json emits the stable envelope with recovered and elapsedMilliseconds")
    func jsonEnvelope() async throws {
        let backend = RestartBackend(recovered: false)
        let capture = RestartCapture()
        try await TrailCommand.execute(
            arguments: ["accessibility", "restart-service", "--confirm", "--json"],
            environment: backend.environment(capture: capture)
        )
        #expect(capture.standardOutput.contains("\"command\":\"accessibility.restart-service\""))
        #expect(capture.standardOutput.contains("\"recovered\":false"))
        #expect(capture.standardOutput.contains("\"elapsedMilliseconds\":1200"))
    }

    @Test("a device without the service fails with the daemon's capability error")
    func unavailable() async {
        let backend = RestartBackend(failure: TrailClientError(code: .capabilityUnavailable, message: "No service."))
        let capture = RestartCapture()
        do {
            try await TrailCommand.execute(
                arguments: ["accessibility", "restart-service", "--confirm", "--json"],
                environment: backend.environment(capture: capture)
            )
            Issue.record("Expected capability_unavailable")
        } catch {}
        #expect(capture.standardOutput.contains("capability_unavailable"))
    }
}

private struct RestartCall: Equatable {
    let deviceID: String
    let confirmed: Bool
}

private final class RestartBackend: Sendable {
    private let calls = Mutex<[RestartCall]>([])
    private let recovered: Bool
    private let failure: TrailClientError?

    init(recovered: Bool = true, failure: TrailClientError? = nil) {
        self.recovered = recovered
        self.failure = failure
    }

    var observed: [RestartCall] { calls.withLock { $0 } }

    func environment(capture: RestartCapture) -> TrailCommandEnvironment {
        let recovered = recovered
        let failure = failure
        return TrailCommandEnvironment(
            variables: ["TRAIL_DEVICE": "ios-device:PHONE"],
            daemonStatus: { .stopped },
            ensureDaemon: { throw TrailClientError(code: .internal, message: "unexpected") },
            shutdownDaemon: { throw TrailClientError(code: .internal, message: "unexpected") },
            devices: { restartDevices() },
            sessions: { throw TrailClientError(code: .internal, message: "unexpected") },
            probeSession: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
            restartAccessibilityService: { deviceID in
                let confirmed = TrailCallConfirmation.isConfirmed
                self.calls.withLock { $0.append(RestartCall(deviceID: deviceID, confirmed: confirmed)) }
                if let failure { throw failure }
                guard confirmed else {
                    throw TrailClientError(
                        code: .confirmationRequired,
                        message: "Confirmation is required: kills the accessibility daemon.",
                        details: [
                            .init(key: "effect", value: "accessibility.service.restart"),
                            .init(key: "scope", value: "session"),
                            .init(key: "summary", value: "Kills the iPhone's accessibility daemon."),
                        ]
                    )
                }
                return AccessibilityServiceRestartResult(
                    deviceID: deviceID,
                    sessionID: "session-restart",
                    generation: 1,
                    recovered: recovered,
                    elapsedMilliseconds: 1_200,
                    metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr-restart")
                )
            },
            openSessionHold: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
            waitForInterrupt: {},
            writeStandardOutput: { capture.appendStandardOutput($0) },
            writeStandardError: { capture.appendStandardError($0) }
        )
    }
}

private final class RestartCapture: Sendable {
    private struct State: Sendable {
        var standardOutput = ""
        var standardError = ""
    }

    private let state = Mutex(State())
    var standardOutput: String { state.withLock { $0.standardOutput } }
    var standardError: String { state.withLock { $0.standardError } }

    func appendStandardOutput(_ value: String) { state.withLock { $0.standardOutput += value } }
    func appendStandardError(_ value: String) { state.withLock { $0.standardError += value } }
}

private func restartDevices() -> DeviceList {
    DeviceList(
        devices: [DeviceDescriptor(
            deviceID: "ios-device:PHONE",
            reference: "ios-device:PHONE",
            platform: .ios,
            environment: .physical,
            name: "iPhone",
            runtime: "iOS 27",
            observedState: .started,
            bootIdentity: "boot-phone",
            sessionReadiness: .ready,
            diagnostic: nil,
            observedMonotonicNanoseconds: 1
        )],
        diagnostics: [],
        metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr-restart")
    )
}
