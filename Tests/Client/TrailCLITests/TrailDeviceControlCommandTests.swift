import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI device control")
struct TrailDeviceControlCommandTests {
    @Test("devices control defaults to get and reports free or held control in human and JSON forms")
    func getControl() async throws {
        let controller = DeviceDriver(
            client: TrailClientAuthor(kind: .mcp, instanceID: "mcp-claude", name: "Claude Code"),
            active: true,
            sinceMonotonicNanoseconds: 7
        )
        let backend = ControlBackend(controller: controller)
        let capture = ControlCapture()

        try await TrailCommand.execute(
            arguments: ["devices", "control"],
            environment: backend.environment(capture: capture)
        )
        try await TrailCommand.execute(
            arguments: ["devices", "control", "get", "--json"],
            environment: backend.environment(capture: capture)
        )

        #expect(backend.calls == ["get:ios-simulator:SIM-1", "get:ios-simulator:SIM-1"])
        #expect(capture.standardOutput.contains("ios-simulator:SIM-1 is controlled by \"Claude Code\" (mcp)."))
        #expect(capture.standardOutput.contains("\"command\":\"devices.control.get\""))
        #expect(capture.standardOutput.contains("\"instanceId\":\"mcp-claude\""))
    }

    @Test("devices control release requires --confirm when held, succeeds with --confirm, and skips confirmation when already free")
    func releaseControlConfirmationAndSuccess() async throws {
        let controller = DeviceDriver(
            client: TrailClientAuthor(kind: .cli, instanceID: "cli-codex", name: "Codex"),
            active: false,
            sinceMonotonicNanoseconds: 12
        )
        let heldBackend = ControlBackend(controller: controller)
        let deniedCapture = ControlCapture()

        do {
            try await TrailCommand.execute(
                arguments: ["devices", "control", "release", "--json"],
                environment: heldBackend.environment(capture: deniedCapture)
            )
            Issue.record("Expected release without --confirm to fail while held.")
        } catch {
            // Failure envelope emitted by runCommand.
        }
        #expect(deniedCapture.standardOutput.contains("confirmation_required"))
        #expect(deniedCapture.standardOutput.contains("Codex"))
        #expect(heldBackend.calls == ["get:ios-simulator:SIM-1"])

        let confirmedCapture = ControlCapture()
        try await TrailCommand.execute(
            arguments: ["devices", "control", "release", "--confirm", "--json"],
            environment: heldBackend.environment(capture: confirmedCapture)
        )
        #expect(heldBackend.calls == ["get:ios-simulator:SIM-1", "release:ios-simulator:SIM-1"])
        #expect(confirmedCapture.standardOutput.contains("\"command\":\"devices.control.release\""))
        #expect(confirmedCapture.standardOutput.contains("\"released\":true"))

        // Already free: no --confirm needed.
        let freeBackend = ControlBackend(controller: nil)
        let freeCapture = ControlCapture()
        try await TrailCommand.execute(
            arguments: ["devices", "control", "release"],
            environment: freeBackend.environment(capture: freeCapture)
        )
        #expect(freeBackend.calls == ["get:ios-simulator:SIM-1", "release:ios-simulator:SIM-1"])
        #expect(freeCapture.standardOutput.contains("ios-simulator:SIM-1 was already free."))
    }
}

private final class ControlBackend: Sendable {
    private let recordedCalls = Mutex<[String]>([])
    private let controller: DeviceDriver?

    init(controller: DeviceDriver?) {
        self.controller = controller
    }

    var calls: [String] { recordedCalls.withLock { $0 } }

    func environment(capture: ControlCapture) -> TrailCommandEnvironment {
        let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "corr-ctrl-cli")
        let controller = self.controller
        return TrailCommandEnvironment(
            variables: ["TRAIL_DEVICE": "ios-simulator:SIM-1"],
            daemonStatus: { .stopped },
            ensureDaemon: { throw TrailClientError(code: .internal, message: "unexpected") },
            shutdownDaemon: { throw TrailClientError(code: .internal, message: "unexpected") },
            devices: {
                DeviceList(
                    devices: [
                        DeviceDescriptor(
                            deviceID: "ios-simulator:SIM-1",
                            reference: "ios-simulator:SIM-1",
                            platform: .ios,
                            environment: .simulator,
                            name: "iPhone Control",
                            runtime: "iOS 27",
                            observedState: .started,
                            bootIdentity: nil,
                            sessionReadiness: .ready,
                            diagnostic: nil,
                            observedMonotonicNanoseconds: 1
                        ),
                    ],
                    diagnostics: [],
                    metadata: metadata
                )
            },
            deviceControl: { deviceID in
                self.recordedCalls.withLock { $0.append("get:\(deviceID)") }
                return DeviceControlState(deviceID: deviceID, controller: controller, metadata: metadata)
            },
            releaseDeviceControl: { deviceID in
                self.recordedCalls.withLock { $0.append("release:\(deviceID)") }
                return DeviceControlReleaseReceipt(
                    deviceID: deviceID,
                    released: controller != nil,
                    previousController: controller,
                    metadata: metadata
                )
            },
            sessions: { throw TrailClientError(code: .internal, message: "unexpected") },
            probeSession: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
            openSessionHold: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
            waitForInterrupt: {},
            writeStandardOutput: { capture.appendStdout($0) },
            writeStandardError: { capture.appendStderr($0) }
        )
    }
}

private final class ControlCapture: Sendable {
    private let stdout = Mutex("")
    private let stderr = Mutex("")

    var standardOutput: String { stdout.withLock { $0 } }
    var standardError: String { stderr.withLock { $0 } }

    func appendStdout(_ text: String) { stdout.withLock { $0 += text } }
    func appendStderr(_ text: String) { stderr.withLock { $0 += text } }
}
