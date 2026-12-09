import Foundation
import TrailLogging
import TrailIOSSimulator
import TrailRuntime
import TrailTools

extension IOSSimulatorToolsProvider: PermissionsToolProvider {
    public func listPermissions(
        bundleID: String,
        for context: ToolSessionContext
    ) async throws -> AppPermissionsProviderPayload {
        try PermissionContract.validate(bundleID: bundleID)
        try requirePermissionContext(context)
        return try await readPermissionCatalog(bundleID: bundleID, context: context)
    }

    public func setPermission(
        bundleID: String,
        kind: PermissionKind,
        status: PermissionStatus,
        for context: ToolSessionContext
    ) async throws -> AppPermissionsProviderPayload {
        try PermissionContract.validate(bundleID: bundleID)
        try requirePermissionContext(context)
        // Writing TCC would report success while the service behind the permission is not
        // running, and the app under test would look broken instead of under-configured.
        try await featureGate.requireFeatures(
            for: .permission(kind.rawValue),
            udid: context.deviceID.nativeIdentifier
        )
        if kind == .notifications {
            guard Self.baseSettableStatuses.contains(status) else {
                throw unsupportedPermissionState(kind: kind, status: status)
            }
            let info: InfoPlistSummary?
            do {
                info = try await readInfoPlist(bundleID: bundleID, context: context)
            } catch {
                IOSSimulatorPermissionsLog.native.debug(
                    "Could not read app display name while setting notifications for \(bundleID, privacy: .hash); using the bundle identifier; cause=\(error: error)"
                )
                info = nil
            }
            try await setNotificationStatus(
                status,
                bundleID: bundleID,
                displayName: info?.displayName ?? bundleID,
                context: context
            )
        } else {
            guard let control = Self.controls[kind],
                  let operations = control.operations[status],
                  !operations.isEmpty
            else {
                throw unsupportedPermissionState(kind: kind, status: status)
            }
            for operation in operations {
                try Task.checkCancellation()
                try await apply(
                    operation,
                    bundleID: bundleID,
                    context: context
                )
            }
        }
        return try await readPermissionCatalog(bundleID: bundleID, context: context)
    }

    public func resetPermissions(
        bundleID: String,
        for context: ToolSessionContext
    ) async throws -> AppPermissionsProviderPayload {
        try PermissionContract.validate(bundleID: bundleID)
        try requirePermissionContext(context)
        _ = try await runRequired(
            SimulatorCommand(
                executable: configuration.xcrunPath,
                arguments: [
                    "simctl", "privacy", context.deviceID.nativeIdentifier,
                    "reset", "all", bundleID,
                ],
                outputLimitBytes: 64 * 1_024
            ),
            operation: "reset application permissions",
            context: context
        )
        try await setNotificationStatus(
            .notDetermined,
            bundleID: bundleID,
            displayName: bundleID,
            context: context
        )
        return try await readPermissionCatalog(bundleID: bundleID, context: context)
    }
}

private extension IOSSimulatorToolsProvider {
    struct InfoPlistSummary: Sendable {
        let keys: [String]
        let displayName: String?
    }

    enum PermissionWrite: Sendable {
        case locationd(action: String, service: String)
        case tcc(service: String, authVersion: Int, authValue: Int?)
    }

    struct PermissionControl: Sendable {
        let tccServices: [String]
        let readsLocationd: Bool
        let settableStatuses: [PermissionStatus]
        let operations: [PermissionStatus: [PermissionWrite]]
        let note: String?
    }

    static let baseSettableStatuses: [PermissionStatus] = [
        .notDetermined, .denied, .granted,
    ]

    static func tccControl(
        service: String,
        authVersion: Int = 1,
        settable: [PermissionStatus] = baseSettableStatuses,
        extra: [PermissionStatus: [PermissionWrite]] = [:]
    ) -> PermissionControl {
        var operations: [PermissionStatus: [PermissionWrite]] = [
            .granted: [.tcc(service: service, authVersion: authVersion, authValue: 2)],
            .denied: [.tcc(service: service, authVersion: authVersion, authValue: 0)],
            .notDetermined: [.tcc(service: service, authVersion: authVersion, authValue: nil)],
        ]
        for (status, value) in extra { operations[status] = value }
        return PermissionControl(
            tccServices: [service],
            readsLocationd: false,
            settableStatuses: settable,
            operations: operations,
            note: nil
        )
    }

    static let controls: [PermissionKind: PermissionControl] = [
        .location: PermissionControl(
            tccServices: [],
            readsLocationd: true,
            settableStatuses: [.notDetermined, .denied, .grantedWhileUsing, .grantedAlways],
            operations: [
                .grantedWhileUsing: [.locationd(action: "grant", service: "location")],
                .grantedAlways: [.locationd(action: "grant", service: "location-always")],
                .denied: [.locationd(action: "revoke", service: "location")],
                .notDetermined: [.locationd(action: "reset", service: "location")],
            ],
            note: nil
        ),
        .camera: tccControl(service: "kTCCServiceCamera"),
        .microphone: tccControl(service: "kTCCServiceMicrophone"),
        .photos: tccControl(
            service: "kTCCServicePhotos",
            authVersion: 2,
            settable: [.notDetermined, .denied, .grantedLimited, .granted],
            extra: [
                .grantedLimited: [
                    .tcc(service: "kTCCServicePhotos", authVersion: 2, authValue: 3),
                ],
            ]
        ),
        .contacts: tccControl(service: "kTCCServiceAddressBook"),
        .calendar: tccControl(service: "kTCCServiceCalendar"),
        .reminders: tccControl(service: "kTCCServiceReminders"),
        .motion: tccControl(service: "kTCCServiceMotion"),
        .mediaLibrary: tccControl(service: "kTCCServiceMediaLibrary"),
        .siri: tccControl(service: "kTCCServiceSiri"),
        .tracking: tccControl(service: "kTCCServiceUserTracking"),
        .bluetooth: tccControl(service: "kTCCServiceBluetoothAlways"),
        .speechRecognition: tccControl(service: "kTCCServiceSpeechRecognition"),
        .faceID: tccControl(service: "kTCCServiceFaceID"),
        .health: PermissionControl(
            tccServices: [],
            readsLocationd: false,
            settableStatuses: [],
            operations: [:],
            note: "Health is not controllable through TCC."
        ),
        .localNetwork: PermissionControl(
            tccServices: [],
            readsLocationd: false,
            settableStatuses: [],
            operations: [:],
            note: "Local Network is not controllable in the iOS Simulator."
        ),
    ]

    func readPermissionCatalog(
        bundleID: String,
        context: ToolSessionContext
    ) async throws -> AppPermissionsProviderPayload {
        let info = try await readInfoPlist(bundleID: bundleID, context: context)
        var declared: [PermissionKind: [String]] = [:]
        for key in info.keys where key.hasSuffix("UsageDescription") {
            declared[Self.permissionKind(forUsageKey: key), default: []].append(key)
        }
        // Only Face ID asks: a Touch ID device has no such permission. Unknown counts as Face ID.
        if declared[.faceID] != nil, await biometricSensor(for: context) ?? .face != .face {
            declared[.faceID] = nil
        }

        async let tccRows = readTCCRows(bundleID: bundleID, context: context)
        async let notificationStatus = readNotificationStatus(
            bundleID: bundleID,
            context: context
        )
        let location = declared[.location] == nil
            ? nil
            : try await readLocationAuthorization(bundleID: bundleID, context: context)
        let rows = try await tccRows
        let notifications = try await notificationStatus
        var permissions: [AppPermission] = [
            AppPermission(
                kind: .notifications,
                status: notifications,
                settableStatuses: Self.baseSettableStatuses,
                nativeIdentifiers: ["UNUserNotificationCenter"],
                // Allow and deny are live; SpringBoard never takes a decision back on its own.
                impacts: Self.impactMap(settable: Self.baseSettableStatuses)
                    .merging([.notDetermined: .springboardRestart]) { $1 }
            ),
        ]

        for (kind, usageKeys) in declared {
            guard let control = Self.controls[kind] else {
                permissions.append(AppPermission(
                    kind: kind,
                    status: .unknown,
                    settableStatuses: [],
                    nativeIdentifiers: usageKeys,
                    note: "The permission is declared but cannot be controlled in the iOS Simulator."
                ))
                continue
            }
            let status: PermissionStatus
            if control.readsLocationd {
                status = Self.locationStatus(authorization: location)
            } else if control.tccServices.isEmpty {
                status = .unknown
            } else if let service = control.tccServices.first(where: { rows[$0] != nil }),
                      let auth = rows[service]
            {
                status = Self.tccStatus(authValue: auth)
            } else {
                status = .notDetermined
            }
            permissions.append(AppPermission(
                kind: kind,
                status: status,
                settableStatuses: control.settableStatuses,
                nativeIdentifiers: usageKeys,
                impacts: Self.impactMap(
                    settable: control.settableStatuses,
                    restartsApp: !control.readsLocationd && !control.tccServices.isEmpty
                ),
                note: control.note
            ))
        }
        return AppPermissionsProviderPayload(
            bundleID: bundleID,
            permissions: permissions,
            note: declared.isEmpty ? "The app declares no usage keys in Info.plist." : nil
        )
    }

    /// A TCC change is written straight to `TCC.db`, which a running app never re-reads: its
    /// process keeps the status it had (measured on iOS 27.2, Contacts, even after a
    /// background/foreground cycle). The app sees it only from a new process, as on a real
    /// device, where revoking a permission in Settings ends the app.
    static func impactMap(
        settable: [PermissionStatus],
        restartsApp: Bool = false
    ) -> [PermissionStatus: PermissionChangeImpact] {
        Dictionary(uniqueKeysWithValues: settable.map { ($0, restartsApp ? .appRestart : .none) })
    }

    static func permissionKind(forUsageKey key: String) -> PermissionKind {
        if key.hasPrefix("NSLocation") { return .location }
        if key == "NSCameraUsageDescription" { return .camera }
        if key == "NSMicrophoneUsageDescription" { return .microphone }
        if key == "NSPhotoLibraryUsageDescription" || key == "NSPhotoLibraryAddUsageDescription" {
            return .photos
        }
        if key == "NSContactsUsageDescription" { return .contacts }
        if key.hasPrefix("NSCalendars") { return .calendar }
        if key.hasPrefix("NSReminders") { return .reminders }
        if key == "NSMotionUsageDescription" { return .motion }
        if key == "NSAppleMusicUsageDescription" { return .mediaLibrary }
        if key == "NSSiriUsageDescription" { return .siri }
        if key == "NSUserTrackingUsageDescription" { return .tracking }
        if key.hasPrefix("NSBluetooth") { return .bluetooth }
        if key == "NSSpeechRecognitionUsageDescription" { return .speechRecognition }
        if key == "NSFaceIDUsageDescription" { return .faceID }
        if key.hasPrefix("NSHealth") { return .health }
        if key == "NSLocalNetworkUsageDescription" { return .localNetwork }
        return .unknown
    }

    func readInfoPlist(
        bundleID: String,
        context: ToolSessionContext
    ) async throws -> InfoPlistSummary {
        let container = try await runRequired(
            SimulatorCommand(
                executable: configuration.xcrunPath,
                arguments: [
                    "simctl", "get_app_container", context.deviceID.nativeIdentifier,
                    bundleID, "app",
                ],
                outputLimitBytes: 64 * 1_024
            ),
            operation: "locate application bundle",
            context: context
        ).standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !container.isEmpty else {
            throw TrailError(
                code: .targetNotFound,
                message: "The application bundle could not be located in the iOS Simulator.",
                details: [.init(key: "bundleId", value: bundleID)]
            )
        }
        let result = try await runRequired(
            SimulatorCommand(
                executable: "/usr/bin/plutil",
                arguments: ["-convert", "json", "-o", "-", "\(container)/Info.plist"],
                outputLimitBytes: 4 * 1_024 * 1_024
            ),
            operation: "read application Info.plist",
            context: context
        )
        guard let data = result.standardOutput.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The application Info.plist could not be decoded.",
                details: [.init(key: "bundleId", value: bundleID)]
            )
        }
        let displayName = (object["CFBundleDisplayName"] as? String)
            ?? (object["CFBundleName"] as? String)
        return InfoPlistSummary(keys: Array(object.keys), displayName: displayName)
    }

    func readTCCRows(
        bundleID: String,
        context: ToolSessionContext
    ) async throws -> [String: Int] {
        let sql = "SELECT service, auth_value FROM access WHERE client='\(bundleID)';"
        guard let result = try await runOptional(
            SimulatorCommand(
                executable: "/usr/bin/sqlite3",
                arguments: [tccDatabasePath(context: context).path, sql],
                outputLimitBytes: 4 * 1_024 * 1_024
            ),
            operation: "read TCC permissions",
            context: context
        ) else { return [:] }
        var rows: [String: Int] = [:]
        for line in result.standardOutput.split(separator: "\n") {
            let fields = line.split(separator: "|", maxSplits: 1).map(String.init)
            if fields.count == 2, let value = Int(fields[1]) { rows[fields[0]] = value }
        }
        return rows
    }

    func readLocationAuthorization(
        bundleID: String,
        context: ToolSessionContext
    ) async throws -> Int? {
        let escaped = bundleID.replacingOccurrences(of: ".", with: "\\.")
        for keyPath in ["i\(escaped):", escaped] {
            guard let result = try await runOptional(
                SimulatorCommand(
                    executable: "/usr/bin/plutil",
                    arguments: [
                        "-extract", "\(keyPath).Authorization", "raw", "-o", "-",
                        locationClientsPath(context: context).path,
                    ],
                    outputLimitBytes: 64 * 1_024
                ),
                operation: "read location authorization",
                context: context
            ) else { continue }
            if let value = Int(result.standardOutput.trimmingCharacters(
                in: .whitespacesAndNewlines
            )) {
                return value
            }
            IOSSimulatorPermissionsLog.native.debug(
                "Could not decode location authorization for \(bundleID, privacy: .hash); value=\(result.standardOutput, privacy: .private)"
            )
        }
        return nil
    }

    func readNotificationStatus(
        bundleID: String,
        context: ToolSessionContext
    ) async throws -> PermissionStatus {
        try await notificationSettingsController.notificationStatus(
            bundleID: bundleID,
            deviceUDID: context.deviceID.nativeIdentifier
        )
    }

    static func tccStatus(authValue: Int) -> PermissionStatus {
        switch authValue {
        case 0: .denied
        case 2: .granted
        case 3: .grantedLimited
        default: .unknown
        }
    }

    static func locationStatus(authorization: Int?) -> PermissionStatus {
        switch authorization {
        case nil: .notDetermined
        case 1: .denied
        case 2: .grantedWhileUsing
        case 4: .grantedAlways
        default: .unknown
        }
    }

    func apply(
        _ operation: PermissionWrite,
        bundleID: String,
        context: ToolSessionContext
    ) async throws {
        switch operation {
        case let .locationd(action, service):
            _ = try await runRequired(
                SimulatorCommand(
                    executable: configuration.xcrunPath,
                    arguments: [
                        "simctl", "privacy", context.deviceID.nativeIdentifier,
                        action, service, bundleID,
                    ],
                    outputLimitBytes: 64 * 1_024
                ),
                operation: "change location permission",
                context: context
            )
        case let .tcc(service, authVersion, authValue):
            let sql: String
            if let authValue {
                sql = "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, indirect_object_identifier, flags) VALUES ('\(service)','\(bundleID)',0,\(authValue),2,\(authVersion),'UNUSED',0);"
            } else {
                sql = "DELETE FROM access WHERE service='\(service)' AND client='\(bundleID)' AND client_type=0;"
            }
            _ = try await runRequired(
                SimulatorCommand(
                    executable: "/usr/bin/sqlite3",
                    arguments: [tccDatabasePath(context: context).path, sql],
                    outputLimitBytes: 64 * 1_024
                ),
                operation: "change TCC permission",
                context: context
            )
        }
    }

    func setNotificationStatus(
        _ status: PermissionStatus,
        bundleID: String,
        displayName: String,
        context: ToolSessionContext
    ) async throws {
        _ = try await notificationSettingsController.setNotificationStatus(
            status,
            bundleID: bundleID,
            displayName: displayName,
            deviceUDID: context.deviceID.nativeIdentifier
        )
    }

    func runRequired(
        _ command: SimulatorCommand,
        operation: String,
        context: ToolSessionContext
    ) async throws -> SimulatorCommandResult {
        let result: SimulatorCommandResult
        do {
            result = try await commandExecutor.run(
                command,
                timeoutNanoseconds: max(1, policy.environmentMutationTimeoutNanoseconds)
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TrailError where error.code == .timeout {
            IOSSimulatorPermissionsLog.native.debug(
                "\(operation, privacy: .private) timed out for \(context.deviceID, privacy: .public); cause=\(error: error)"
            )
            throw TrailError(
                code: .timeout,
                message: "The iOS Simulator permission operation exceeded its deadline.",
                retryable: true,
                details: [.init(key: "deviceId", value: context.deviceID.rawValue)]
            )
        } catch {
            IOSSimulatorPermissionsLog.native.debug(
                "\(operation, privacy: .private) failed for \(context.deviceID, privacy: .public); cause=\(error: error)"
            )
            throw permissionTransportError(context: context)
        }
        guard result.termination.succeeded else {
            IOSSimulatorPermissionsLog.native.debug(
                "\(operation, privacy: .private) returned a native failure for \(context.deviceID, privacy: .public); stderr=\(result.standardError, privacy: .private)"
            )
            throw permissionTransportError(context: context)
        }
        if !result.standardError.isEmpty {
            IOSSimulatorPermissionsLog.native.debug(
                "\(operation, privacy: .private) completed with a diagnostic for \(context.deviceID, privacy: .public); stderr=\(result.standardError, privacy: .private)"
            )
        }
        return result
    }

    func runOptional(
        _ command: SimulatorCommand,
        operation: String,
        context: ToolSessionContext
    ) async throws -> SimulatorCommandResult? {
        do {
            let result = try await commandExecutor.run(
                command,
                timeoutNanoseconds: max(1, policy.environmentMutationTimeoutNanoseconds)
            )
            guard result.termination.succeeded else {
                IOSSimulatorPermissionsLog.native.debug(
                    "Optional \(operation, privacy: .private) was unavailable for \(context.deviceID, privacy: .public); stderr=\(result.standardError, privacy: .private)"
                )
                return nil
            }
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            IOSSimulatorPermissionsLog.native.debug(
                "Optional \(operation, privacy: .private) failed for \(context.deviceID, privacy: .public); cause=\(error: error)"
            )
            return nil
        }
    }

    func permissionTransportError(context: ToolSessionContext) -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: "Could not inspect or change iOS Simulator permissions.",
            retryable: true,
            details: [.init(key: "deviceId", value: context.deviceID.rawValue)]
        )
    }

    func unsupportedPermissionState(
        kind: PermissionKind,
        status: PermissionStatus
    ) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "The permission does not accept the requested state in the iOS Simulator.",
            details: [
                .init(key: "kind", value: kind.rawValue),
                .init(key: "status", value: status.rawValue),
            ]
        )
    }

    func requirePermissionContext(_ context: ToolSessionContext) throws {
        guard context.deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator Tools provider cannot serve this device namespace."
            )
        }
    }

    func simulatorDataURL(context: ToolSessionContext) -> URL {
        IOSSimulatorNotificationSettingsController.simulatorDataDirectory(
            udid: context.deviceID.nativeIdentifier
        )
    }

    func tccDatabasePath(context: ToolSessionContext) -> URL {
        simulatorDataURL(context: context).appendingPathComponent("Library/TCC/TCC.db")
    }

    func locationClientsPath(context: ToolSessionContext) -> URL {
        simulatorDataURL(context: context)
            .appendingPathComponent("Library/Caches/locationd/clients.plist")
    }
}

private enum IOSSimulatorPermissionsLog {
    static let native = TrailLogger(.ios, "permissions")
}
