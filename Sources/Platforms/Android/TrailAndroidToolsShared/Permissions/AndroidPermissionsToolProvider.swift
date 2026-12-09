import Foundation
import TrailAndroidShared
import TrailRuntime
import TrailTools

package struct AndroidRuntimePermission: Sendable, Hashable {
    package let name: String
    package let granted: Bool
    package let flags: String

    package init(name: String, granted: Bool, flags: String) {
        self.name = name
        self.granted = granted
        self.flags = flags
    }
}

package struct AndroidRuntimePermissionParser: Sendable {
    package init() {}

    package func parse(_ output: String) -> [AndroidRuntimePermission] {
        var permissions: [AndroidRuntimePermission] = []
        var seen: Set<String> = []
        var isInRuntimeSection = false

        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "runtime permissions:" {
                isInRuntimeSection = true
                continue
            }
            guard isInRuntimeSection else { continue }
            guard line.first?.isWhitespace == true,
                  let separator = trimmed.firstIndex(of: ":")
            else {
                isInRuntimeSection = false
                continue
            }

            let name = String(trimmed[..<separator])
            let remainder = trimmed[trimmed.index(after: separator)...]
                .trimmingCharacters(in: .whitespaces)
            guard Self.isSafeNativeName(name),
                  remainder.hasPrefix("granted="),
                  let granted = Self.grantedValue(remainder)
            else {
                isInRuntimeSection = false
                continue
            }
            guard seen.insert(name).inserted else { continue }
            permissions.append(AndroidRuntimePermission(
                name: name,
                granted: granted,
                flags: Self.flagsValue(remainder),
            ))
        }
        return permissions
    }

    package static func fold(
        kind: PermissionKind,
        permissions: [AndroidRuntimePermission],
    ) -> PermissionStatus {
        if kind == .location {
            let fine = permissions.first { $0.name.hasSuffix("ACCESS_FINE_LOCATION") }
            let coarse = permissions.first { $0.name.hasSuffix("ACCESS_COARSE_LOCATION") }
            let background = permissions.first {
                $0.name.hasSuffix("ACCESS_BACKGROUND_LOCATION")
            }
            if background?.granted == true { return .grantedAlways }
            if fine?.granted == true { return .granted }
            if coarse?.granted == true { return .grantedApproximate }

            let statuses = permissions.map(Self.nativeStatus)
            if statuses.allSatisfy({ $0 == .notDetermined }) { return .notDetermined }
            if statuses.contains(.denied) { return .denied }
            return .notDetermined
        }

        let statuses = Set(permissions.map(Self.nativeStatus))
        if statuses.count == 1, let status = statuses.first { return status }
        if statuses.contains(.granted) { return .mixed }
        // denied + not-determined means the user has denied at least part of this group.
        return .denied
    }

    static func isSafeNativeName(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 45, 46, 48 ... 57, 65 ... 90, 95, 97 ... 122: true
            default: false
            }
        }
    }

    private static func grantedValue(_ remainder: String) -> Bool? {
        let raw = remainder.dropFirst("granted=".count).prefix { $0 != "," }
        return switch raw {
        case "true": true
        case "false": false
        default: nil
        }
    }

    private static func flagsValue(_ remainder: String) -> String {
        guard let start = remainder.range(of: "flags=[")?.upperBound,
              let end = remainder[start...].firstIndex(of: "]")
        else { return "" }
        return String(remainder[start ..< end])
    }

    private static func nativeStatus(_ permission: AndroidRuntimePermission) -> PermissionStatus {
        if permission.granted { return .granted }
        let deniedFlags = ["USER_SET", "USER_FIXED", "POLICY_FIXED", "SYSTEM_FIXED"]
        return deniedFlags.contains(where: permission.flags.contains) ? .denied : .notDetermined
    }
}

package extension AndroidToolsBacking {
    func listPermissions(
        bundleID: String,
        for context: ToolSessionContext,
    ) async throws -> AppPermissionsProviderPayload {
        try PermissionContract.validate(bundleID: bundleID)
        try validate(context)
        let instance = try await requireInstance(for: context)
        return try await readPermissionCatalog(
            bundleID: bundleID,
            instance: instance,
            context: context,
        ).payload
    }

    func setPermission(
        bundleID: String,
        kind: PermissionKind,
        status: PermissionStatus,
        for context: ToolSessionContext,
    ) async throws -> AppPermissionsProviderPayload {
        try PermissionContract.validate(bundleID: bundleID)
        try validate(context)
        let instance = try await requireInstance(for: context)
        let current = try await readPermissionCatalog(
            bundleID: bundleID,
            instance: instance,
            context: context,
        )
        guard kind != .unknown else {
            throw TrailError(
                code: .invalidArgument,
                message: "Unmapped Android runtime permissions are read-only through this contract.",
                details: [
                    .init(key: "bundleId", value: bundleID),
                    .init(key: "kind", value: kind.rawValue),
                ],
            )
        }
        guard let permission = current.payload.permissions.first(where: { $0.kind == kind }),
              let nativePermissions = current.groups[kind],
              !nativePermissions.isEmpty
        else {
            throw TrailError(
                code: .targetNotFound,
                message: "The application does not declare the requested Android permission group.",
                details: [
                    .init(key: "bundleId", value: bundleID),
                    .init(key: "kind", value: kind.rawValue),
                ],
            )
        }
        guard permission.settableStatuses.contains(status) else {
            throw TrailError(
                code: .invalidArgument,
                message: "The permission does not accept the requested state on Android.",
                details: [
                    .init(key: "bundleId", value: bundleID),
                    .init(key: "kind", value: kind.rawValue),
                    .init(key: "status", value: status.rawValue),
                ],
            )
        }

        try await applyPermission(
            bundleID: bundleID,
            kind: kind,
            status: status,
            nativePermissions: nativePermissions,
            instance: instance,
            context: context,
        )
        return try await readPermissionCatalog(
            bundleID: bundleID,
            instance: instance,
            context: context,
        ).payload
    }

    func resetPermissions(
        bundleID: String,
        for context: ToolSessionContext,
    ) async throws -> AppPermissionsProviderPayload {
        try PermissionContract.validate(bundleID: bundleID)
        try validate(context)
        let instance = try await requireInstance(for: context)
        let current = try await readPermissionCatalog(
            bundleID: bundleID,
            instance: instance,
            context: context,
        )

        for permission in current.runtimePermissions
            where androidNativePermissionKinds[permission.name] != nil
        {
            try Task.checkCancellation()
            do {
                _ = try await runPermissionADB(
                    ["pm", "revoke", bundleID, permission.name],
                    operation: "permissions.reset.revoke",
                    instance: instance,
                    context: context,
                )
                _ = try await runPermissionADB(
                    [
                        "pm", "clear-permission-flags", bundleID, permission.name,
                        "user-set", "user-fixed",
                    ],
                    operation: "permissions.reset.clear-flags",
                    instance: instance,
                    context: context,
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Hard-restricted and non-revocable permissions are expected on some API levels.
                // Reset is intentionally best-effort per native permission, but never silent.
                AndroidEnvironmentToolsLog.native.debug(
                    "Could not reset one Android runtime permission; continuing with the catalog.",
                    [
                        "device": .public(context.deviceID),
                        "app": .hash(bundleID),
                        "permission": .private(permission.name),
                        "error.type": .type(of: error),
                        "cause": .error(error),
                    ]
                )
            }
        }

        return try await readPermissionCatalog(
            bundleID: bundleID,
            instance: instance,
            context: context,
        ).payload
    }
}

private struct AndroidPermissionCatalog: Sendable {
    let payload: AppPermissionsProviderPayload
    let groups: [PermissionKind: [AndroidRuntimePermission]]
    let runtimePermissions: [AndroidRuntimePermission]
}

private let androidNativePermissionKinds: [String: PermissionKind] = [
    "android.permission.ACCESS_FINE_LOCATION": .location,
    "android.permission.ACCESS_COARSE_LOCATION": .location,
    "android.permission.ACCESS_BACKGROUND_LOCATION": .location,
    "android.permission.CAMERA": .camera,
    "android.permission.RECORD_AUDIO": .microphone,
    "android.permission.READ_MEDIA_IMAGES": .photos,
    "android.permission.READ_MEDIA_VIDEO": .photos,
    "android.permission.READ_MEDIA_VISUAL_USER_SELECTED": .photos,
    "android.permission.READ_MEDIA_AUDIO": .mediaLibrary,
    "android.permission.READ_EXTERNAL_STORAGE": .storage,
    "android.permission.WRITE_EXTERNAL_STORAGE": .storage,
    "android.permission.POST_NOTIFICATIONS": .notifications,
    "android.permission.READ_CONTACTS": .contacts,
    "android.permission.WRITE_CONTACTS": .contacts,
    "android.permission.GET_ACCOUNTS": .contacts,
    "android.permission.READ_CALENDAR": .calendar,
    "android.permission.WRITE_CALENDAR": .calendar,
    "android.permission.BODY_SENSORS": .sensors,
    "android.permission.BODY_SENSORS_BACKGROUND": .sensors,
    "android.permission.ACTIVITY_RECOGNITION": .motion,
    "android.permission.READ_PHONE_STATE": .phone,
    "android.permission.READ_PHONE_NUMBERS": .phone,
    "android.permission.CALL_PHONE": .phone,
    "android.permission.READ_CALL_LOG": .phone,
    "android.permission.WRITE_CALL_LOG": .phone,
    "android.permission.ADD_VOICEMAIL": .phone,
    "android.permission.USE_SIP": .phone,
    "android.permission.ANSWER_PHONE_CALLS": .phone,
    "android.permission.ACCEPT_HANDOVER": .phone,
    "android.permission.SEND_SMS": .sms,
    "android.permission.RECEIVE_SMS": .sms,
    "android.permission.READ_SMS": .sms,
    "android.permission.RECEIVE_WAP_PUSH": .sms,
    "android.permission.RECEIVE_MMS": .sms,
    "android.permission.BLUETOOTH_SCAN": .nearbyDevices,
    "android.permission.BLUETOOTH_ADVERTISE": .nearbyDevices,
    "android.permission.BLUETOOTH_CONNECT": .nearbyDevices,
    "android.permission.NEARBY_WIFI_DEVICES": .nearbyDevices,
    "android.permission.UWB_RANGING": .nearbyDevices,
]

private extension AndroidToolsBacking {
    func readPermissionCatalog(
        bundleID: String,
        instance: AndroidRunningInstance,
        context: ToolSessionContext,
    ) async throws -> AndroidPermissionCatalog {
        let result = try await runPermissionADB(
            ["dumpsys", "package", bundleID],
            operation: "permissions.list",
            instance: instance,
            context: context,
            outputLimitBytes: 8 * 1024 * 1024,
        )
        try await verifyEnvironmentBootFence(
            instance,
            operation: "permissions.list",
            context: context,
        )
        let runtime = AndroidRuntimePermissionParser().parse(result.standardOutput)
        guard !runtime.isEmpty else {
            return AndroidPermissionCatalog(
                payload: AppPermissionsProviderPayload(
                    bundleID: bundleID,
                    permissions: [],
                    note: "The application declares no Android runtime permissions (targetSdk < 23 or it is not installed).",
                ),
                groups: [:],
                runtimePermissions: [],
            )
        }

        var groups: [PermissionKind: [AndroidRuntimePermission]] = [:]
        var unknownPermissions: [AndroidRuntimePermission] = []
        for permission in runtime {
            guard let kind = androidNativePermissionKinds[permission.name] else {
                unknownPermissions.append(permission)
                continue
            }
            groups[kind, default: []].append(permission)
        }

        var permissions = groups.map { kind, nativePermissions in
            let settable = Self.settableStatuses(kind: kind, permissions: nativePermissions)
            let status = AndroidRuntimePermissionParser.fold(
                kind: kind,
                permissions: nativePermissions,
            )
            return AppPermission(
                kind: kind,
                status: status,
                settableStatuses: settable,
                nativeIdentifiers: nativePermissions.map(\.name),
                impacts: Self.permissionImpacts(
                    kind: kind,
                    current: status,
                    targets: settable,
                ),
                note: nil,
            )
        }
        permissions.append(contentsOf: unknownPermissions.map { permission in
            AppPermission(
                kind: .unknown,
                status: AndroidRuntimePermissionParser.fold(
                    kind: .unknown,
                    permissions: [permission],
                ),
                settableStatuses: [],
                nativeIdentifiers: [permission.name],
                note: "This unmapped Android runtime permission is read-only through this contract.",
            )
        })
        return AndroidPermissionCatalog(
            payload: AppPermissionsProviderPayload(bundleID: bundleID, permissions: permissions),
            groups: groups,
            runtimePermissions: runtime,
        )
    }

    func applyPermission(
        bundleID: String,
        kind: PermissionKind,
        status: PermissionStatus,
        nativePermissions: [AndroidRuntimePermission],
        instance: AndroidRunningInstance,
        context: ToolSessionContext,
    ) async throws {
        let ordered = nativePermissions.enumerated().sorted { lhs, rhs in
            let lhsBackground = lhs.element.name.contains("BACKGROUND") ? 1 : 0
            let rhsBackground = rhs.element.name.contains("BACKGROUND") ? 1 : 0
            if lhsBackground != rhsBackground { return lhsBackground < rhsBackground }
            return lhs.offset < rhs.offset
        }.map(\.element)

        var appliedCount = 0
        for permission in ordered {
            try Task.checkCancellation()
            let isFine = permission.name.hasSuffix("ACCESS_FINE_LOCATION")
            let isBackground = permission.name.hasSuffix("ACCESS_BACKGROUND_LOCATION")
            let commands: [[String]]
            switch status {
            case .granted:
                commands = [
                    isBackground
                        ? ["pm", "revoke", bundleID, permission.name]
                        : ["pm", "grant", bundleID, permission.name],
                ]
            case .grantedAlways:
                commands = [["pm", "grant", bundleID, permission.name]]
            case .grantedApproximate:
                commands = [
                    (isFine || isBackground)
                        ? ["pm", "revoke", bundleID, permission.name]
                        : ["pm", "grant", bundleID, permission.name],
                ]
            case .denied:
                commands = [
                    ["pm", "revoke", bundleID, permission.name],
                    ["pm", "set-permission-flags", bundleID, permission.name, "user-fixed"],
                ]
            case .notDetermined:
                commands = [
                    ["pm", "revoke", bundleID, permission.name],
                    [
                        "pm", "clear-permission-flags", bundleID, permission.name,
                        "user-set", "user-fixed",
                    ],
                ]
            case .grantedWhileUsing, .grantedLimited, .mixed, .unknown:
                throw TrailError(
                    code: .invalidArgument,
                    message: "The requested permission state is not settable on Android.",
                    details: [
                        .init(key: "kind", value: kind.rawValue),
                        .init(key: "status", value: status.rawValue),
                    ],
                )
            }

            if try await attemptPermissionCommands(
                commands,
                bundleID: bundleID,
                nativePermission: permission.name,
                instance: instance,
                context: context,
            ) {
                appliedCount += 1
            }
        }

        guard appliedCount > 0 else {
            throw TrailError(
                code: .actionOutcomeUnknown,
                message: "No native permission in the requested Android group could be changed.",
                details: [
                    .init(key: "bundleId", value: bundleID),
                    .init(key: "kind", value: kind.rawValue),
                    .init(key: "status", value: status.rawValue),
                ],
            )
        }
    }

    func attemptPermissionCommands(
        _ commands: [[String]],
        bundleID: String,
        nativePermission: String,
        instance: AndroidRunningInstance,
        context: ToolSessionContext,
    ) async throws -> Bool {
        do {
            for command in commands {
                _ = try await runPermissionADB(
                    command,
                    operation: "permissions.set",
                    instance: instance,
                    context: context,
                )
            }
            return true
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Android permission groups may include hard-restricted natives. Preserve the oracle's
            // partial-success behavior while retaining the cause in debug telemetry.
            AndroidEnvironmentToolsLog.native.debug(
                "Could not mutate one Android runtime permission; continuing with its group.",
                [
                    "device": .public(context.deviceID),
                    "app": .hash(bundleID),
                    "permission": .private(nativePermission),
                    "error.type": .type(of: error),
                    "cause": .error(error),
                ]
            )
            return false
        }
    }

    func runPermissionADB(
        _ shellArguments: [String],
        operation: String,
        instance: AndroidRunningInstance,
        context: ToolSessionContext,
        outputLimitBytes: Int = 256 * 1024,
    ) async throws -> AndroidCommandResult {
        var shellArguments = shellArguments
        // `pm grant|revoke|set-permission-flags|clear-permission-flags` act on a user; without
        // `--user` they take the shell's own, which a second user (Secure Folder, a work profile)
        // makes a forbidden one. The flag goes right after the subcommand.
        if shellArguments.count > 1, shellArguments[0] == "pm",
           ["grant", "revoke", "set-permission-flags", "clear-permission-flags"].contains(shellArguments[1]),
           let adbPath = adbExecutablePath
        {
            let user = await AndroidDeviceUser.resolve(
                adbPath: adbPath, serial: instance.serial, executor: commandExecutor
            )
            shellArguments.insert(contentsOf: user.arguments, at: 2)
        }
        return try await runEnvironmentADB(
            // Every word is data (bundle id, permission name from the device's own dump): one
            // shell word each, quoted unless it holds nothing a shell reads.
            ["-s", instance.serial, "shell"] + shellArguments.map(AndroidShell.quoteUnlessPlain),
            operation: operation,
            context: context,
            outputLimitBytes: outputLimitBytes,
        )
    }

    static func settableStatuses(
        kind: PermissionKind,
        permissions: [AndroidRuntimePermission],
    ) -> [PermissionStatus] {
        guard kind != .unknown else { return [] }
        guard kind == .location else { return [.notDetermined, .denied, .granted] }

        var statuses: [PermissionStatus] = [.notDetermined, .denied]
        if permissions.contains(where: { $0.name.hasSuffix("ACCESS_COARSE_LOCATION") }) {
            statuses.append(.grantedApproximate)
        }
        statuses.append(.granted)
        if permissions.contains(where: { $0.name.hasSuffix("ACCESS_BACKGROUND_LOCATION") }) {
            statuses.append(.grantedAlways)
        }
        return statuses
    }

    static func permissionImpacts(
        kind _: PermissionKind,
        current: PermissionStatus,
        targets: [PermissionStatus],
    ) -> [PermissionStatus: PermissionChangeImpact] {
        Dictionary(uniqueKeysWithValues: targets.map { target in
            let impact: PermissionChangeImpact = if current == target || !isGrantedLike(current) {
                .none
            } else if current == .grantedApproximate,
                      target == .granted || target == .grantedAlways
            {
                .none
            } else if current == .granted || current == .grantedWhileUsing,
                      target == .grantedAlways
            {
                .none
            } else {
                .appRestart
            }
            return (target, impact)
        })
    }

    static func isGrantedLike(_ status: PermissionStatus) -> Bool {
        switch status {
        case .granted, .grantedWhileUsing, .grantedAlways, .grantedApproximate,
             .grantedLimited, .mixed:
            true
        case .notDetermined, .denied, .unknown:
            false
        }
    }
}
