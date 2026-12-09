import Foundation
import TrailLogging
import TrailIOSSimulator
import TrailRuntime
import TrailTools

/// An application's notification authorization in a booted Simulator, read and changed live.
public protocol IOSSimulatorNotificationSettingsControlling: Sendable {
    func notificationStatus(bundleID: String, deviceUDID: String) async throws -> PermissionStatus

    /// Applies `status` (`notDetermined`, `denied` or `granted`) and answers the state read back.
    /// `granted` and `denied` are live; taking a decision back (`notDetermined`) restarts
    /// SpringBoard, which ends the apps that are running.
    func setNotificationStatus(
        _ status: PermissionStatus,
        bundleID: String,
        displayName: String,
        deviceUDID: String
    ) async throws -> PermissionStatus
}

/// Talks to SpringBoard's BulletinBoard server from inside the Simulator, the way Settings does.
///
/// SpringBoard reads `Library/BulletinBoard/VersionedSectionInfo.plist` only at boot and keeps the
/// state in memory: a file written while the device runs changes nothing until the next boot, and
/// SpringBoard can no longer persist a choice made on screen if the file is kept from it. Measured
/// on iOS 26.2: through the settings connection a change is live in 0.5 s, the app
/// under test keeps running, Settings shows it, and it survives a reboot.
///
/// The server never takes a decision back: a section set to "not determined" comes back denied,
/// and there is no call that removes a section. So `notDetermined` removes the application's
/// section from the file and restarts SpringBoard, which reloads it (the apps running end with it).
public actor IOSSimulatorNotificationSettingsController: IOSSimulatorNotificationSettingsControlling {
    static let recipe = IOSSimulatorGuestHelperRecipe(
        name: "trail-sim-notification-settings",
        source: Bundle.module.url(forResource: "trail-sim-notification-settings", withExtension: "m"),
        version: "v1",
        frameworks: ["Foundation"],
        entitlements: ["com.apple.bulletinboard.settings"]
    )

    /// SpringBoard back and answering after a restart, measured at 3–6 s.
    static let springBoardReturnTimeout: Duration = .seconds(30)
    private static let logger = TrailLogger(.ios, "notification-settings")

    private let helper: IOSSimulatorGuestHelper
    private let configuration: IOSSimulatorConfiguration
    private let commandExecutor: any SimulatorCommandExecuting
    private let simulatorDataDirectory: @Sendable (String) -> URL
    /// Pause between reads while SpringBoard restarts.
    private let springBoardPollInterval: Duration

    public init(
        configuration: IOSSimulatorConfiguration,
        commandExecutor: any SimulatorCommandExecuting,
        simulatorDataDirectory: @escaping @Sendable (String) -> URL = IOSSimulatorNotificationSettingsController.simulatorDataDirectory,
        springBoardPollInterval: Duration = .milliseconds(500)
    ) {
        self.springBoardPollInterval = springBoardPollInterval
        self.configuration = configuration
        self.commandExecutor = commandExecutor
        self.simulatorDataDirectory = simulatorDataDirectory
        helper = IOSSimulatorGuestHelper(
            recipe: Self.recipe,
            configuration: configuration,
            commandExecutor: commandExecutor
        )
    }

    public func notificationStatus(bundleID: String, deviceUDID: String) async throws -> PermissionStatus {
        try Self.status(from: await helper.run(deviceUDID: deviceUDID, arguments: ["status", bundleID]))
    }

    public func setNotificationStatus(
        _ status: PermissionStatus,
        bundleID: String,
        displayName: String,
        deviceUDID: String
    ) async throws -> PermissionStatus {
        if status == .notDetermined {
            return try await forgetDecision(bundleID: bundleID, deviceUDID: deviceUDID)
        }
        let value = switch status {
        case .denied: "1"
        case .granted: "2"
        default:
            throw TrailError(
                code: .invalidArgument,
                message: "Notifications can be set to not_determined, denied or granted.",
                details: [.init(key: "status", value: status.rawValue)]
            )
        }
        return try Self.status(from: await helper.run(
            deviceUDID: deviceUDID,
            arguments: ["set", bundleID, value, displayName]
        ))
    }

    /// The device's data directory (`…/CoreSimulator/Devices/<udid>/data`).
    public static func simulatorDataDirectory(udid: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Developer/CoreSimulator/Devices", isDirectory: true)
            .appendingPathComponent(udid, isDirectory: true)
            .appendingPathComponent("data", isDirectory: true)
    }

    private func forgetDecision(bundleID: String, deviceUDID: String) async throws -> PermissionStatus {
        guard try await notificationStatus(bundleID: bundleID, deviceUDID: deviceUDID) != .notDetermined else {
            return .notDetermined
        }
        let file = simulatorDataDirectory(deviceUDID)
            .appendingPathComponent("Library/BulletinBoard/VersionedSectionInfo.plist")
        // A file left immutable (Trail used to lock it) would keep SpringBoard from saving anything.
        try await required(
            SimulatorCommand(executable: "/usr/bin/chflags", arguments: ["nouchg", file.path], outputLimitBytes: 64 * 1_024),
            operation: "unlock the notification settings"
        )
        let delete = try await commandExecutor.run(
            SimulatorCommand(
                executable: "/usr/libexec/PlistBuddy",
                arguments: ["-c", "Delete :sectionInfo:\(bundleID)", file.path],
                outputLimitBytes: 64 * 1_024
            ),
            timeoutNanoseconds: 10_000_000_000
        )
        if !delete.termination.succeeded {
            // SpringBoard had not saved the section yet: the reload below forgets it all the same.
            guard (delete.standardOutput + delete.standardError).contains("Does Not Exist") else {
                throw Self.commandFailed("remove the notification decision", result: delete)
            }
            Self.logger.debug(
                "No saved notification section for \(bundleID, privacy: .hash); restarting SpringBoard to drop the live one"
            )
        }
        try await required(
            SimulatorCommand(
                executable: configuration.xcrunPath,
                arguments: ["simctl", "spawn", deviceUDID, "launchctl", "kickstart", "-k", "system/com.apple.SpringBoard"],
                outputLimitBytes: 64 * 1_024
            ),
            operation: "restart SpringBoard"
        )
        return try await statusAfterSpringBoardReturns(bundleID: bundleID, deviceUDID: deviceUDID)
    }

    /// Reads until SpringBoard answers again; while it restarts the helper gets no answer (exit 4).
    private func statusAfterSpringBoardReturns(bundleID: String, deviceUDID: String) async throws -> PermissionStatus {
        let clock = ContinuousClock()
        let deadline = clock.now + Self.springBoardReturnTimeout
        while true {
            let result = try await helper.run(deviceUDID: deviceUDID, arguments: ["status", bundleID])
            if result.succeeded || clock.now >= deadline {
                return try Self.status(from: result)
            }
            Self.logger.debug(
                "SpringBoard not answering yet after restart for \(deviceUDID, privacy: .id); exit=\(result.exitCode.map(String.init) ?? "signal", privacy: .private)"
            )
            try await Task.sleep(for: springBoardPollInterval)
        }
    }

    private func required(_ command: SimulatorCommand, operation: String) async throws {
        let result = try await commandExecutor.run(command, timeoutNanoseconds: 30_000_000_000)
        guard result.termination.succeeded else { throw Self.commandFailed(operation, result: result) }
    }

    private static func commandFailed(_ operation: String, result: SimulatorCommandResult) -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: "Could not \(operation) in the iOS Simulator.",
            retryable: true,
            details: [.init(key: "cause", value: result.standardError)]
        )
    }

    /// The helper's JSON line: `{"present":false}` (nothing recorded: the app has not asked) or
    /// `{"present":true,"authorizationStatus":N}` with UNAuthorizationStatus values.
    static func status(from result: IOSSimulatorGuestHelperResult) throws -> PermissionStatus {
        guard result.succeeded else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS notification settings helper failed.",
                retryable: result.exitCode == 4,
                details: [
                    .init(key: "exitCode", value: result.exitCode.map(String.init) ?? "signal"),
                    .init(key: "settingHelper", value: result.standardError),
                ]
            )
        }
        guard let data = result.standardOutput.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let present = object["present"] as? Bool
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The iOS notification settings helper returned invalid JSON.",
                details: [.init(key: "output", value: result.standardOutput)]
            )
        }
        guard present else { return .notDetermined }
        switch object["authorizationStatus"] as? Int {
        case 0: return .notDetermined
        case 1: return .denied
        // Authorized, provisional and ephemeral all deliver notifications.
        case 2, 3, 4: return .granted
        default: return .unknown
        }
    }
}
