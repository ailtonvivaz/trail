import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI Permissions")
struct TrailPermissionsCommandTests {
    @Test("Permissions list, set and reset expose the complete finite surface")
    func operations() async throws {
        let backend = PermissionsCLIBackend()
        let capture = PermissionsCLICapture()
        let environment = backend.environment(capture: capture)

        try await TrailCommand.execute(
            arguments: ["permissions", "list", "--app", permissionCLIApp],
            environment: environment
        )
        try await TrailCommand.execute(
            arguments: [
                "permissions", "set", "--app", permissionCLIApp,
                "--kind", "camera", "--status", "denied",
            ],
            environment: environment
        )
        try await TrailCommand.execute(
            arguments: ["permissions", "reset", "--app", permissionCLIApp, "--json"],
            environment: environment
        )

        #expect(backend.calls == [
            "list:\(permissionCLIApp)",
            "set:\(permissionCLIApp):camera:denied",
            "reset:\(permissionCLIApp)",
        ])
        #expect(capture.standardOutput.contains("camera\tgranted"))
        #expect(capture.standardOutput.contains("camera\tdenied"))
        #expect(capture.standardOutput.contains("\"command\":\"permissions reset\""))
        let jsonLine = try #require(capture.standardOutput.split(separator: "\n").last)
        let envelope = try #require(
            JSONSerialization.jsonObject(with: Data(jsonLine.utf8)) as? [String: Any]
        )
        let data = try #require(envelope["data"] as? [String: Any])
        let permissions = try #require(data["permissions"] as? [[String: Any]])
        let impacts = try #require(permissions.first?["impacts"] as? [[String: Any]])
        #expect(impacts.contains { impact in
            impact["status"] as? String == "granted"
                && impact["impact"] as? String == "none"
        })
    }

    @Test("Unknown kind fails before device discovery")
    func rejectsUnknownKind() async {
        let backend = PermissionsCLIBackend()
        let capture = PermissionsCLICapture()
        do {
            try await TrailCommand.execute(
                arguments: [
                    "permissions", "set", "--app", permissionCLIApp,
                    "--kind", "made-up", "--status", "denied", "--json",
                ],
                environment: backend.environment(capture: capture)
            )
            Issue.record("Expected invalid permission kind")
        } catch {
            // runCommand emitted the stable error envelope.
        }
        #expect(backend.calls.isEmpty)
        #expect(capture.standardOutput.contains("invalid_argument"))
    }
}

private let permissionCLIApp = "com.example.Permissions"

private final class PermissionsCLIBackend: Sendable {
    private struct State: Sendable {
        var calls: [String] = []
        var cameraStatus = PermissionStatus.granted
    }

    private let state = Mutex(State())
    var calls: [String] { state.withLock { $0.calls } }

    func environment(capture: PermissionsCLICapture) -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            variables: ["TRAIL_DEVICE": "ios-simulator:PERMISSIONS"],
            daemonStatus: { .stopped },
            ensureDaemon: { throw permissionsCLIUnexpected() },
            shutdownDaemon: { throw permissionsCLIUnexpected() },
            devices: {
                self.state.withLock { $0.calls.append("devices") }
                return permissionsCLIDevices()
            },
            sessions: { throw permissionsCLIUnexpected() },
            probeSession: { _ in throw permissionsCLIUnexpected() },
            listAppPermissions: { _, bundleID in
                let status = self.state.withLock { state in
                    state.calls.append("list:\(bundleID)")
                    return state.cameraStatus
                }
                return permissionsCLIResult(bundleID: bundleID, cameraStatus: status)
            },
            setAppPermission: { _, bundleID, kind, status in
                self.state.withLock { state in
                    state.calls.append("set:\(bundleID):\(kind.rawValue):\(status.rawValue)")
                    state.cameraStatus = status
                }
                return permissionsCLIResult(bundleID: bundleID, cameraStatus: status)
            },
            resetAppPermissions: { _, bundleID in
                self.state.withLock { state in
                    state.calls.append("reset:\(bundleID)")
                    state.cameraStatus = .notDetermined
                }
                return permissionsCLIResult(bundleID: bundleID, cameraStatus: .notDetermined)
            },
            openSessionHold: { _ in throw permissionsCLIUnexpected() },
            waitForInterrupt: {},
            writeStandardOutput: { capture.appendOutput($0) },
            writeStandardError: { capture.appendError($0) }
        )
    }
}

private final class PermissionsCLICapture: Sendable {
    private struct State: Sendable { var output = ""; var error = "" }
    private let state = Mutex(State())
    var standardOutput: String { state.withLock { $0.output } }

    func appendOutput(_ value: String) { state.withLock { $0.output += value } }
    func appendError(_ value: String) { state.withLock { $0.error += value } }
}

private func permissionsCLIDevices() -> DeviceList {
    DeviceList(
        devices: [DeviceDescriptor(
            deviceID: "ios-simulator:PERMISSIONS",
            reference: "ios-simulator:PERMISSIONS",
            platform: .ios,
            environment: .simulator,
            name: "Permissions Simulator",
            runtime: "iOS test",
            observedState: .started,
            bootIdentity: "boot-permissions",
            sessionReadiness: .ready,
            diagnostic: nil,
            observedMonotonicNanoseconds: 1
        )],
        diagnostics: [],
        metadata: .init(protocolVersion: .current, correlationID: "corr-permissions")
    )
}

private func permissionsCLIResult(
    bundleID: String,
    cameraStatus: PermissionStatus
) -> AppPermissionsResult {
    AppPermissionsResult(
        deviceID: "ios-simulator:PERMISSIONS",
        sessionID: "session-permissions",
        generation: 1,
        bundleID: bundleID,
        permissions: [
            AppPermission(
                kind: .camera,
                status: cameraStatus,
                settableStatuses: [.notDetermined, .denied, .granted],
                nativeIdentifiers: ["NSCameraUsageDescription"],
                impacts: [.notDetermined: .none, .denied: .none, .granted: .none]
            ),
            AppPermission(
                kind: .notifications,
                status: .notDetermined,
                settableStatuses: [.notDetermined, .denied, .granted],
                nativeIdentifiers: ["UNUserNotificationCenter"],
                impacts: [.notDetermined: .none, .denied: .none, .granted: .none]
            ),
        ],
        note: nil,
        metadata: .init(protocolVersion: .current, correlationID: "corr-permissions")
    )
}

private func permissionsCLIUnexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected Permissions CLI operation.")
}
