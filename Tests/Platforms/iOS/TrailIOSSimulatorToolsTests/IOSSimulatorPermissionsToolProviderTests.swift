import Foundation
import Synchronization
import Testing
import TrailIOSSimulator
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
@testable import TrailIOSSimulatorTools

@Suite("iOS Simulator Permissions")
struct IOSSimulatorPermissionsToolProviderTests {
    @Test("Declared usage keys, Notifications, TCC, locationd and read-only states are normalized")
    func listsDeclaredPermissions() async throws {
        try await withPermissionFixture { fixture in
            let executor = PermissionCommandExecutor(
                tcc: ["kTCCServiceCamera": 2, "kTCCServicePhotos": 3],
                locationAuthorization: 4
            )
            let toolbox = try fixture.toolbox(executor: executor)
            let result = try await fixture.withAccess { access in
                try await toolbox.listPermissions(
                    bundleID: permissionBundleID,
                    using: access
                )
            }

            #expect(result.permissions.map(\.kind) == [
                .camera, .health, .location, .notifications, .photos,
            ])
            #expect(result.permissions.first(where: { $0.kind == .camera })?.status == .granted)
            #expect(result.permissions.first(where: { $0.kind == .photos })?.status == .grantedLimited)
            #expect(result.permissions.first(where: { $0.kind == .location })?.status == .grantedAlways)
            #expect(result.permissions.first(where: { $0.kind == .notifications })?.status == .notDetermined)
            let health = try #require(result.permissions.first(where: { $0.kind == .health }))
            #expect(health.status == .unknown)
            #expect(health.settableStatuses.isEmpty)
            #expect(health.note == "Health is not controllable through TCC.")
            // A running app never re-reads TCC.db; only locationd changes reach it live.
            let camera = try #require(result.permissions.first(where: { $0.kind == .camera }))
            #expect(camera.impacts.values.allSatisfy { $0 == .appRestart })
            let location = try #require(result.permissions.first(where: { $0.kind == .location }))
            #expect(location.impacts.values.allSatisfy { $0 == .none })
        }
    }

    @Test("TCC and notification mutations are reread and confirmed in the same ordered mutation")
    func confirmsMutations() async throws {
        try await withPermissionFixture { fixture in
            let executor = PermissionCommandExecutor(
                tcc: ["kTCCServiceCamera": 2],
                locationAuthorization: nil
            )
            let notifications = FakeNotificationSettings()
            let toolbox = try fixture.toolbox(executor: executor, notifications: notifications)
            let results = try await fixture.withAccess { access in
                let denied = try await toolbox.setPermission(
                    bundleID: permissionBundleID,
                    kind: .camera,
                    status: .denied,
                    using: access
                )
                let notifications = try await toolbox.setPermission(
                    bundleID: permissionBundleID,
                    kind: .notifications,
                    status: .granted,
                    using: access
                )
                return (denied, notifications)
            }

            #expect(results.0.permissions.permissions.first(where: { $0.kind == .camera })?.status == .denied)
            #expect(results.1.permissions.permissions.first(where: { $0.kind == .notifications })?.status == .granted)
            #expect(executor.commands.contains { command in
                command.executable == "/usr/bin/sqlite3"
                    && command.arguments.last?.contains("kTCCServiceCamera") == true
                    && command.arguments.last?.contains("auth_value") == true
            })
            // Notifications change live through BulletinBoard, never through the plist on disk.
            #expect(await notifications.writes == [
                .init(status: .granted, bundleID: permissionBundleID, displayName: "Permissions Sample"),
            ])
            #expect(!executor.commands.contains { command in
                command.arguments.contains { $0.contains("BulletinBoard") }
                    || command.executable == "/usr/bin/chflags"
            })
        }
    }

    @Test("Reset clears controllable states and confirms Ask")
    func resetsPermissions() async throws {
        try await withPermissionFixture { fixture in
            let executor = PermissionCommandExecutor(
                tcc: ["kTCCServiceCamera": 2, "kTCCServicePhotos": 3],
                locationAuthorization: 4
            )
            let notifications = FakeNotificationSettings(status: .granted)
            let toolbox = try fixture.toolbox(executor: executor, notifications: notifications)
            let result = try await fixture.withAccess { access in
                try await toolbox.resetPermissions(
                    bundleID: permissionBundleID,
                    using: access
                )
            }

            #expect(result.permissions.permissions
                .filter { !$0.settableStatuses.isEmpty }
                .allSatisfy { $0.status == .notDetermined })
            #expect(executor.commands.contains { command in
                command.arguments == [
                    "simctl", "privacy", "IOS-PERMISSIONS-TEST",
                    "reset", "all", permissionBundleID,
                ]
            })
            #expect(await notifications.writes.map(\.status) == [.notDetermined])
        }
    }

    @Test("Unsafe bundle identifiers are rejected before native work")
    func rejectsUnsafeBundleIdentifier() throws {
        for value in ["", "com.example'; DELETE", "../Sample", "com.example/Trail"] {
            do {
                try PermissionContract.validate(bundleID: value)
                Issue.record("Expected unsafe bundle identifier: \(value)")
            } catch let error as TrailError {
                #expect(error.code == .invalidArgument)
                #expect(error.details == [.init(key: "field", value: "bundleId")])
            }
        }
    }
}

private let permissionBundleID = "com.example.Permissions"

private func withPermissionFixture<Result: Sendable>(
    _ operation: (PermissionRuntimeFixture) async throws -> Result
) async throws -> Result {
    let fixture = try PermissionRuntimeFixture()
    do {
        let result = try await operation(fixture)
        _ = await fixture.runtime.shutdown()
        return result
    } catch {
        _ = await fixture.runtime.shutdown()
        throw error
    }
}

private struct PermissionRuntimeFixture: Sendable {
    let deviceID: DeviceID
    let runtime: RuntimeCoordinator
    let owner: SessionOwnerRequest
    let configuration: IOSSimulatorConfiguration

    init() throws {
        deviceID = try DeviceID(
            namespace: .iOSSimulator,
            nativeIdentifier: "IOS-PERMISSIONS-TEST"
        )
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "Permissions Simulator",
            runtime: "iOS test",
            observedState: .started,
            bootIdentity: "boot-permissions",
            observedMonotonicNanoseconds: 1
        )
        runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-permissions",
            adapters: [FakeSessionAdapter(namespace: .iOSSimulator, devices: [device])],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "permissions-tests",
            operation: "permissions",
            correlationID: "permissions-tests"
        )
        configuration = IOSSimulatorConfiguration(
            dataDirectory: URL(fileURLWithPath: "/private/tmp/trail-permissions-tests"),
            xcrunPath: "/usr/bin/xcrun-permissions-test"
        )
    }

    func toolbox(
        executor: PermissionCommandExecutor,
        notifications: FakeNotificationSettings = FakeNotificationSettings()
    ) throws -> TrailToolbox {
        try TrailToolbox(providers: [IOSSimulatorToolsProvider(
            configuration: configuration,
            commandExecutor: executor,
            notificationSettingsController: notifications
        )])
    }

    func withAccess<Result: Sendable>(
        _ operation: @Sendable (DeviceSessionAccess) async throws -> Result
    ) async throws -> Result {
        try await runtime.withSession(deviceID: deviceID, owner: owner, operation: operation)
    }
}

private final class PermissionCommandExecutor: SimulatorCommandExecuting, Sendable {
    private struct State: Sendable {
        var commands: [SimulatorCommand] = []
        var tcc: [String: Int]
        var locationAuthorization: Int?
    }

    private let state: Mutex<State>

    init(tcc: [String: Int], locationAuthorization: Int?) {
        state = Mutex(State(tcc: tcc, locationAuthorization: locationAuthorization))
    }

    var commands: [SimulatorCommand] { state.withLock { $0.commands } }

    func run(
        _ command: SimulatorCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> SimulatorCommandResult {
        state.withLock { state in
            state.commands.append(command)
            let arguments = command.arguments
            if arguments.starts(with: ["simctl", "get_app_container"]) {
                return success("/Applications/Permissions.app\n")
            }
            if command.executable == "/usr/bin/plutil",
               arguments.starts(with: ["-convert", "json"])
            {
                return success(Self.infoJSON)
            }
            if command.executable == "/usr/bin/sqlite3", arguments.last?.hasPrefix("SELECT") == true {
                return success(state.tcc.keys.sorted().map { "\($0)|\(state.tcc[$0]!)" }
                    .joined(separator: "\n"))
            }
            if command.executable == "/usr/bin/sqlite3", let sql = arguments.last {
                if sql.hasPrefix("DELETE") {
                    for service in state.tcc.keys where sql.contains(service) { state.tcc[service] = nil }
                } else {
                    for service in ["kTCCServiceCamera", "kTCCServicePhotos"] where sql.contains(service) {
                        state.tcc[service] = sql.contains(",0,0,2,") ? 0 : (sql.contains(",0,3,2,") ? 3 : 2)
                    }
                }
                return success()
            }
            if command.executable == "/usr/bin/plutil", arguments.contains("raw"),
               arguments.contains(where: { $0.contains("locationd") })
            {
                guard let authorization = state.locationAuthorization else { return failure() }
                return success("\(authorization)\n")
            }
            if arguments.starts(with: ["simctl", "privacy"]), arguments.contains("reset") {
                state.tcc.removeAll()
                state.locationAuthorization = nil
                return success()
            }
            if arguments.starts(with: ["simctl", "privacy"]), arguments.contains("grant") {
                state.locationAuthorization = arguments.contains("location-always") ? 4 : 2
                return success()
            }
            if arguments.starts(with: ["simctl", "privacy"]), arguments.contains("revoke") {
                state.locationAuthorization = 1
                return success()
            }
            return success()
        }
    }

    func start(_: SimulatorCommand) -> any SimulatorRunningCommand {
        PermissionCompletedCommand()
    }

    private static let infoJSON = #"{"CFBundleDisplayName":"Permissions Sample","NSCameraUsageDescription":"Camera","NSPhotoLibraryUsageDescription":"Photos","NSLocationWhenInUseUsageDescription":"Location","NSHealthShareUsageDescription":"Health"}"#
}

actor FakeNotificationSettings: IOSSimulatorNotificationSettingsControlling {
    struct Write: Equatable, Sendable {
        let status: PermissionStatus
        let bundleID: String
        let displayName: String
    }

    private var status: PermissionStatus
    private(set) var writes: [Write] = []

    init(status: PermissionStatus = .notDetermined) {
        self.status = status
    }

    func notificationStatus(bundleID _: String, deviceUDID _: String) -> PermissionStatus {
        status
    }

    func setNotificationStatus(
        _ status: PermissionStatus,
        bundleID: String,
        displayName: String,
        deviceUDID _: String
    ) -> PermissionStatus {
        writes.append(.init(status: status, bundleID: bundleID, displayName: displayName))
        self.status = status
        return status
    }
}

private struct PermissionCompletedCommand: SimulatorRunningCommand {
    func wait() async throws -> SimulatorCommandResult { success() }
    func terminate() async -> SimulatorCommandResult? { success() }
}

private func success(_ output: String = "") -> SimulatorCommandResult {
    SimulatorCommandResult(
        termination: .exited(0),
        standardOutput: output,
        standardError: ""
    )
}

private func failure() -> SimulatorCommandResult {
    SimulatorCommandResult(
        termination: .exited(1),
        standardOutput: "",
        standardError: "missing"
    )
}
