import ArgumentParser
import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI --confirm")
struct TrailConfirmCommandTests {
    @Test("--confirm parses on every command that needs a confirmation, and defaults to off")
    func parsesConfirm() async throws {
        let commands: [[String]] = [
            ["location", "set", "--latitude", "1", "--longitude", "2"],
            ["location", "trip", "start", "00000000-0000-0000-0000-000000000001", "--mode", "car"],
            ["location", "trip", "start", "-23.55,-46.63", "--mode", "car"],
            ["clipboard", "write", "x"],
            ["accessibility", "set", "--key", "text-size", "--value", "large"],
            ["accessibility", "restore", "--from", "-"],
            ["accessibility", "restart-service"],
            ["screen-reader", "on"],
            ["screen-reader", "off"],
            ["app", "uninstall", "com.example.app"],
            ["app", "reset", "com.example.app"],
            ["app", "clear-data", "com.example.app"],
        ]
        for arguments in commands {
            let without = try await TrailCommand.asyncParseAsRoot(arguments)
            #expect(confirmed(without) == false, "\(arguments) must default to unconfirmed")
            let with = try await TrailCommand.asyncParseAsRoot(arguments + ["--confirm"])
            #expect(confirmed(with) == true, "\(arguments) must accept --confirm")
        }
    }

    @Test("a confirmation_required refusal prints the effect, the summary and the --confirm hint")
    func refusalText() async {
        let backend = ConfirmBackend()
        let capture = ConfirmCapture()
        do {
            try await TrailCommand.execute(
                arguments: ["location", "set", "--latitude", "1", "--longitude", "2"],
                environment: backend.environment(capture: capture)
            )
            Issue.record("Expected confirmation_required")
        } catch {}
        let text = capture.standardError
        #expect(text.contains("error [confirmation_required]"))
        #expect(text.contains("effect: location.simulate"))
        #expect(text.contains("summary: Simulates a location on this iPhone."))
        #expect(text.contains("--confirm"))
        // The id that ties the error to the daemon's log, as the Desktop copies it.
        #expect(text.contains("correlationId: 01KCONFIRMCORRELATION"))
        #expect(backend.observed == [false])
    }

    @Test("with --confirm the client call runs with TrailCallConfirmation.isConfirmed set")
    func confirmedCall() async throws {
        let backend = ConfirmBackend()
        let capture = ConfirmCapture()
        try await TrailCommand.execute(
            arguments: ["location", "set", "--latitude", "1", "--longitude", "2", "--confirm"],
            environment: backend.environment(capture: capture)
        )
        #expect(backend.observed == [true])
        #expect(capture.standardError.isEmpty)
    }

    @Test("the refusal lines carry the effect and summary only when the details have them")
    func refusalLines() {
        let lines = TrailCommandErrorDetails.confirmationLines(for: [
            .init(key: "effect", value: "app.reset"),
            .init(key: "scope", value: "session"),
            .init(key: "summary", value: "Erases data.\nAll of it."),
        ])
        #expect(lines.first == "  effect: app.reset")
        #expect(lines.contains("  summary: Erases data. All of it."))
        #expect(lines.last?.contains("--confirm") == true)
        #expect(TrailCommandErrorDetails.confirmationLines(for: []).count == 1)
    }
}

private func confirmed(_ command: any ParsableCommand) -> Bool? {
    switch command {
    case let value as LocationCommand.Set: value.confirmation.confirm
    case let value as LocationCommand.Trip.Start: value.confirmation.confirm
    case let value as ClipboardCommand.Write: value.confirmation.confirm
    case let value as AccessibilitySettingSetCommand: value.confirmation.confirm
    case let value as AccessibilitySettingsRestoreCommand: value.confirmation.confirm
    case let value as AccessibilityServiceRestartCommand: value.confirmation.confirm
    case let value as ScreenReaderCommandGroup.On: value.confirmation.confirm
    case let value as ScreenReaderCommandGroup.Off: value.confirmation.confirm
    case let value as ApplicationUninstallCommand: value.confirmation.confirm
    case let value as ApplicationResetCommand: value.confirmation.confirm
    case let value as ApplicationClearDataCommand: value.confirmation.confirm
    default: nil
    }
}

private final class ConfirmCapture: Sendable {
    private let error = Mutex("")
    var standardError: String { error.withLock { $0 } }
    func appendStandardError(_ value: String) { error.withLock { $0 += value } }
}

private final class ConfirmBackend: Sendable {
    private let seen = Mutex<[Bool]>([])
    var observed: [Bool] { seen.withLock { $0 } }

    func environment(capture: ConfirmCapture) -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            variables: ["TRAIL_DEVICE": "ios-simulator:CONFIRM"],
            daemonStatus: { .stopped },
            ensureDaemon: { throw unexpected() },
            shutdownDaemon: { throw unexpected() },
            devices: { confirmDevices() },
            sessions: { throw unexpected() },
            probeSession: { _ in throw unexpected() },
            setLocation: { deviceID, latitude, longitude, _ in
                let confirmed = TrailCallConfirmation.isConfirmed
                self.seen.withLock { $0.append(confirmed) }
                guard confirmed else {
                    throw TrailClientError(
                        code: .confirmationRequired,
                        message: "Confirmation is required: Simulates a location on this iPhone.",
                        correlationID: "01KCONFIRMCORRELATION",
                        details: [
                            .init(key: "effect", value: "location.simulate"),
                            .init(key: "scope", value: "session"),
                            .init(key: "summary", value: "Simulates a location on this iPhone."),
                        ]
                    )
                }
                return LocationMutationResult(
                    deviceID: deviceID,
                    sessionID: "session-confirm",
                    generation: 1,
                    mutation: .set,
                    coordinates: try LocationCoordinates(latitude: latitude, longitude: longitude),
                    metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr-confirm")
                )
            },
            openSessionHold: { _ in throw unexpected() },
            waitForInterrupt: {},
            writeStandardOutput: { _ in },
            writeStandardError: { capture.appendStandardError($0) }
        )
    }
}

private func unexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected confirm CLI test operation.")
}

private func confirmDevices() -> DeviceList {
    DeviceList(
        devices: [DeviceDescriptor(
            deviceID: "ios-simulator:CONFIRM",
            reference: "ios-simulator:CONFIRM",
            platform: .ios,
            environment: .simulator,
            name: "Confirm Simulator",
            runtime: "iOS 27.2",
            observedState: .started,
            bootIdentity: "boot-confirm",
            sessionReadiness: .ready,
            diagnostic: nil,
            observedMonotonicNanoseconds: 1
        )],
        diagnostics: [],
        metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr-confirm")
    )
}
