import Foundation
import Synchronization
import TrailIOSDevice
import TrailRuntime
import TrailTools

/// The appearance and accessibility settings of a physical iPhone, over the device's configuration service
/// (the one behind Xcode's environment overrides): appearance, text size, Reduce Motion, Reduce Transparency and the
/// color filter. The tree and hit test of the same capability are a separate capability; see
/// `IOSDeviceAccessibilityTreePending.swift`.
///
/// - a change needs a confirmation (once per Session).
/// - the raw value the device had is written to the restore ledger BEFORE the first change of that setting and
///   put back at the end of the Session (after a lost connection, at the next acquisition). The original is read
///   first, so a setting the device refuses to read is not changed (nothing could put it back).
/// - Increase Contrast is read by its own action (the typed read has no getter for it) and written by the typed
///   write; Button Shapes is Show Borders. Bold text, invert colors and display size are not offered.
extension IOSDeviceToolsProvider: AccessibilityToolProvider {
    public func accessibilitySettings(
        mode: AccessibilitySettingsReadMode,
        for context: ToolSessionContext
    ) async throws -> AccessibilitySettingsPayload {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        return try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceStateToolsConnection).self,
            capability: .accessibility,
            operation: "settings.read",
            missing: .osVersion,
            kind: .read
        ) { connection in
            try await Self.readAccessibilitySettings(mode: mode, connection: connection)
        }
    }

    public func applyAccessibilitySetting(
        key: AccessibilitySettingKey,
        value: String,
        for context: ToolSessionContext
    ) async throws -> AccessibilitySettingMutationPayload {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        let changeGuard = IOSDeviceSessionChangeGuard(access: context.access)
        let result = Mutex<AccessibilitySettingMutationPayload?>(nil)
        _ = try await context.access.performOrderedMutation(label: "tools.accessibility.settings.set") {
            let payload = try await IOSDeviceToolCall.run(
                context,
                as: (any IOSDeviceStateToolsConnection).self,
                capability: .accessibility,
                operation: "settings.set",
                missing: .osVersion,
                kind: .change
            ) { connection in
                try await Self.applyAccessibilitySetting(
                    key: key,
                    value: value,
                    connection: connection,
                    changeGuard: changeGuard
                )
            }
            result.withLock { $0 = payload }
        }
        guard let payload = result.withLock({ $0 }) else {
            throw TrailError(
                code: .internal,
                message: "The accessibility setting mutation omitted its confirmed result."
            )
        }
        return payload
    }

    /// Kills `axauditd` so launchd reopens it (the service that went silent). The connection asks the
    /// Session's confirmation itself (`accessibility.service.restart`, once per Session) before anything is
    /// killed. An ordered mutation: nothing else runs on the Session while the daemon restarts.
    public func restartAccessibilityService(
        for context: ToolSessionContext
    ) async throws -> AccessibilityServiceRestartPayload {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        let result = Mutex<AccessibilityServiceRestartPayload?>(nil)
        _ = try await context.access.performOrderedMutation(label: "tools.accessibility.service.restart") {
            let payload = try await IOSDeviceToolCall.run(
                context,
                as: (any IOSDeviceAccessibilityServiceRestarting).self,
                capability: .accessibility,
                operation: "restartService",
                missing: .osVersion,
                kind: .change
            ) { connection in
                try await Self.restartAccessibilityService(connection: connection)
            }
            result.withLock { $0 = payload }
        }
        guard let payload = result.withLock({ $0 }) else {
            throw TrailError(
                code: .internal,
                message: "The accessibility service restart omitted its result."
            )
        }
        return payload
    }

    public func restoreAccessibilitySettings(
        _ settings: [AccessibilitySettingState],
        for context: ToolSessionContext
    ) async throws -> AccessibilitySettingsPayload {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        let changeGuard = IOSDeviceSessionChangeGuard(access: context.access)
        _ = try await context.access.performOrderedMutation(label: "tools.accessibility.settings.restore") {
            try await IOSDeviceToolCall.run(
                context,
                as: (any IOSDeviceStateToolsConnection).self,
                capability: .accessibility,
                operation: "settings.restore",
                missing: .osVersion,
                kind: .change
            ) { connection in
                try await Self.restoreAccessibilitySettings(
                    settings,
                    connection: connection,
                    changeGuard: changeGuard
                )
            }
        }
        return try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceStateToolsConnection).self,
            capability: .accessibility,
            operation: "settings.restore",
            missing: .osVersion,
            kind: .read
        ) { connection in
            try await Self.readAccessibilitySettings(mode: .full, connection: connection)
        }
    }

    // MARK: Steps (take the connection and the guard, not the Session: tested with fakes)

    static func restartAccessibilityService(
        connection: any IOSDeviceAccessibilityServiceRestarting
    ) async throws -> AccessibilityServiceRestartPayload {
        let result = try await connection.restartAccessibilityService()
        return AccessibilityServiceRestartPayload(
            recovered: result.recovered,
            elapsedMilliseconds: result.elapsedMilliseconds
        )
    }

    static func readAccessibilitySettings(
        mode: AccessibilitySettingsReadMode,
        connection: any IOSDeviceStateToolsConnection
    ) async throws -> AccessibilitySettingsPayload {
        let snapshot = try await IOSDeviceAccessibilityMapper.readSnapshot(connection)
        IOSDeviceConfigurationCache.of(connection).store(snapshot)
        let keys = AccessibilitySettingsCatalog.expectedKeys(mode: mode, catalog: IOSDeviceAccessibilityMapper.catalog)
        return try AccessibilitySettingsPayload(
            mode: mode,
            catalog: IOSDeviceAccessibilityMapper.catalog,
            settings: keys.map { key in try IOSDeviceAccessibilityMapper.state(for: key, in: snapshot) }
        )
    }

    static func applyAccessibilitySetting(
        key: AccessibilitySettingKey,
        value: String,
        connection: any IOSDeviceStateToolsConnection,
        changeGuard: any IOSDeviceChangeGuarding
    ) async throws -> AccessibilitySettingMutationPayload {
        try AccessibilitySettingsCatalog.validate(key: key, value: value, in: IOSDeviceAccessibilityMapper.catalog)
        guard let setting = IOSDeviceAccessibilityMapper.setting(for: key),
              let wire = IOSDeviceAccessibilityMapper.wireJSON(for: key, value: value)
        else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The physical iOS device cannot take that accessibility value.",
                details: [.init(key: "setting", value: key.rawValue), .init(key: "value", value: value)]
            )
        }
        let services = try connection.configurationServices()
        try await changeGuard.confirm(ConfirmationRequest(
            effect: .accessibilitySettingsChange,
            summary: "Changes the \(key.rawValue) setting of this iPhone to \(value) until the Session ends; Trail "
                + "then puts the previous value back."
        ))

        let cache = IOSDeviceConfigurationCache.of(connection)
        // Always asks the device: the value recorded as "original" is what the end of the Session puts back, and a
        // cached read could predate a change the user made on the iPhone itself.
        let before = try await IOSDeviceAccessibilityMapper.readSnapshot(connection)
        cache.store(before)
        let previous = try IOSDeviceAccessibilityMapper.state(for: key, in: before)
        // The raw value is what goes back: a setting the device will not read cannot be put back, so it is not changed.
        guard let original = before.values[setting] else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The accessibility setting is unavailable on this physical iOS device.",
                details: [.init(key: "setting", value: key.rawValue)]
            )
        }
        try await changeGuard.recordRestore(
            .accessibility(setting),
            original: IOSDeviceConfigurationRestore(setting: setting, valueJSON: original)
        )
        do {
            try await services.applySetting(setting, valueJSON: wire)
        } catch {
            // Leave no stale value in the cache: the next read or change must ask the device for the truth.
            cache.invalidate()
            throw error
        }

        let updated = cache.updating(setting, wireJSON: wire)
        let current = try IOSDeviceAccessibilityMapper.state(for: key, in: updated)
        return AccessibilitySettingMutationPayload(previous: previous, current: current)
    }

    static func restoreAccessibilitySettings(
        _ targets: [AccessibilitySettingState],
        connection: any IOSDeviceStateToolsConnection,
        changeGuard: any IOSDeviceChangeGuarding
    ) async throws {
        try AccessibilitySettingsCatalog.validateRestoreSnapshot(
            targets,
            catalogKeys: IOSDeviceAccessibilityMapper.catalogKeys
        )
        let services = try connection.configurationServices()
        try await changeGuard.confirm(ConfirmationRequest(
            effect: .accessibilitySettingsChange,
            summary: "Puts the accessibility settings of this iPhone back to the snapshot the caller saved."
        ))
        let cache = IOSDeviceConfigurationCache.of(connection)
        var snapshot = try await IOSDeviceAccessibilityMapper.readSnapshot(connection)
        cache.store(snapshot)
        for target in targets where target.supported {
            guard let targetValue = target.value,
                  let setting = IOSDeviceAccessibilityMapper.setting(for: target.key),
                  let wire = IOSDeviceAccessibilityMapper.wireJSON(for: target.key, value: targetValue)
            else { continue }
            let current = try IOSDeviceAccessibilityMapper.state(for: target.key, in: snapshot)
            guard current.supported, let currentValue = current.value else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "A restorable accessibility setting became unavailable.",
                    details: [.init(key: "setting", value: target.key.rawValue)]
                )
            }
            if currentValue == targetValue { continue }
            // Keeps the Session's own original (the first one wins), so the end of the Session still undoes it.
            if let original = snapshot.values[setting] {
                try await changeGuard.recordRestore(
                    .accessibility(setting),
                    original: IOSDeviceConfigurationRestore(setting: setting, valueJSON: original)
                )
            }
            do {
                try await services.applySetting(setting, valueJSON: wire)
            } catch {
                cache.invalidate()
                throw error
            }
            snapshot = try await IOSDeviceAccessibilityMapper.readSnapshot(connection)
            cache.store(snapshot)
            let confirmed = try IOSDeviceAccessibilityMapper.state(for: target.key, in: snapshot)
            guard confirmed.value == targetValue else {
                throw TrailError(
                    code: .actionOutcomeUnknown,
                    message: "Accessibility settings restore could not be confirmed.",
                    details: [.init(key: "setting", value: target.key.rawValue)]
                )
            }
        }
    }
}

/// Per-generation cache of the device's last configuration snapshot (`IOSDeviceGenerationAttachments`), so a live
/// slider drag avoids 14 XPC `readSettings` round-trips per tick while still keeping the real original before the
/// first mutation.
final class IOSDeviceConfigurationCache: Sendable {
    private let snapshot = Mutex<IOSDeviceConfigurationSnapshot?>(nil)

    static func of(_ connection: any IOSDeviceStateToolsConnection) -> IOSDeviceConfigurationCache {
        connection.attachments.value(IOSDeviceConfigurationCache.self) {
            IOSDeviceConfigurationCache()
        }
    }

    func store(_ newValue: IOSDeviceConfigurationSnapshot) {
        snapshot.withLock { $0 = newValue }
    }

    func invalidate() {
        snapshot.withLock { $0 = nil }
    }

    @discardableResult
    func updating(_ setting: IOSDeviceConfigurationSetting, wireJSON: String) -> IOSDeviceConfigurationSnapshot {
        snapshot.withLock { current in
            var values = current?.values ?? [:]
            var unreadable = current?.unreadable ?? [:]
            values[setting] = wireJSON
            unreadable.removeValue(forKey: setting)
            let updated = IOSDeviceConfigurationSnapshot(values: values, unreadable: unreadable)
            current = updated
            return updated
        }
    }
}
