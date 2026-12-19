import TrailIOSAccessibility
import CoreGraphics
import TrailLogging
import Synchronization
import TrailIOSSimulator
import TrailRuntime
import TrailTools

extension IOSSimulatorToolsProvider: AccessibilityToolProvider {
    private static let accessibilityLogger = TrailLogger(.ios, "accessibility.settings")
    private static let treeLogger = TrailLogger(.ios, "accessibility.tree")
    public func accessibilityTree(
        for context: ToolSessionContext
    ) async throws -> AccessibilityTreePayload {
        try requireAccessibilityContext(context)
        let geometry = try await context.access.screenGeometry().geometry
        let report = try await IOSSimulatorAccessibilityRead.recoveringStaleRoot {
            try await accessibilityInspector.captureTreeReport(
                deviceUDID: context.deviceID.nativeIdentifier,
                geometry: geometry
            )
        } restore: {
            try await context.access.withPlatformConnection(as: (any IOSScreenReaderConnection).self) {
                try await $0.voiceOverController().restoreAppAccess()
            }
        }
        // Each node's owner is its guest process's bundle: an alert or remote view from another
        // process stays visible and filterable. One lookup per process, not per node, and the
        // same attribution Perception reads the app with (`IOSAccessibilityTree.attributed`).
        let processIDs = report.nodes.indices.map { position in
            position < report.processIDs.count ? report.processIDs[position] : nil
        }
        let owners = IOSSimulatorProcessIdentity.applicationIDs(of: [report.rootProcessID] + processIDs)
        let nodes = zip(report.nodes, owners.dropFirst()).map { node, owner in
            node.withApplicationID(owner)
        }
        return try AccessibilityTreePayload(
            geometry: geometry,
            nodes: nodes,
            applicationID: owners[0],
            truncationReason: report.truncationReason,
            keyboardFrame: try await keyboardFrame(beside: nodes, deviceUDID: context.deviceID.nativeIdentifier, geometry: geometry)
        )
    }

    /// The software keyboard's frame, from the automation view, when the screen reader's read has
    /// keys on screen. That read hangs the keyboard's unnamed parts (suggestions, the area under the
    /// keys) loose beside the keys with no container; the automation view holds them in one, so a
    /// second read (~50 ms, only with keys up) says which unnamed elements are the keyboard's.
    private func keyboardFrame(
        beside nodes: [AccessibilityNode],
        deviceUDID: String,
        geometry: ScreenGeometry
    ) async throws -> ScreenRect? {
        let keyBit = IOSAccessibilityRoles.keyboardKeyTraitBit
        guard nodes.contains(where: { ($0.traitsRaw ?? 0) & keyBit != 0 }) else { return nil }
        let report: IOSSimulatorAccessibilityTreeReport
        do {
            report = try await accessibilityInspector.capturePerceptionTreeReport(
                deviceUDID: deviceUDID,
                geometry: geometry
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The tree itself was read; without the keyboard's frame its unnamed parts stay in the
            // tree as content, which the reader can still see. Better than no tree.
            Self.treeLogger.debug(
                "Keys on screen, automation read for the keyboard's frame failed: \(error: error)"
            )
            return nil
        }
        if let reason = report.truncationReason {
            // A cut read can hold half a container: a wrong frame would hide app content.
            Self.treeLogger.debug(
                "Keys on screen, automation read for the keyboard's frame was truncated (\(reason, privacy: .private)): unnamed elements stay content."
            )
            return nil
        }
        let frame = IOSAccessibilityPerceptionMapper.keyboardFrame(
            in: IOSAccessibilitySurfaceAdapter.tree(report, geometry: geometry)
        )
        if let frame {
            Self.treeLogger.debug(
                "Keyboard identity from the automation view: x \(frame.x, privacy: .public) y \(frame.y, privacy: .public) w \(frame.width, privacy: .public) h \(frame.height, privacy: .public)."
            )
        } else {
            Self.treeLogger.debug(
                "Keys on screen but the automation view has no system keyboard (an app keypad, or no focused field): unnamed elements stay content."
            )
        }
        return frame
    }

    public func accessibilityHitTest(
        at point: NormalizedPoint,
        for context: ToolSessionContext
    ) async throws -> AccessibilityHitTestPayload {
        try requireAccessibilityContext(context)
        let geometry = try await context.access.screenGeometry().geometry
        let viewport = geometry.viewportInScreenPoints
        let screenPoint = CGPoint(
            x: viewport.x + point.x * viewport.width,
            y: viewport.y + point.y * viewport.height
        )
        let node = try await accessibilityInspector.hitTest(
            deviceUDID: context.deviceID.nativeIdentifier,
            pointInScreenPoints: screenPoint,
            geometry: geometry
        )
        return AccessibilityHitTestPayload(geometry: geometry, node: node)
    }

    public func accessibilitySettings(
        mode: AccessibilitySettingsReadMode,
        for context: ToolSessionContext
    ) async throws -> AccessibilitySettingsPayload {
        try requireAccessibilityContext(context)
        return try await readSettings(mode: mode, deviceUDID: context.deviceID.nativeIdentifier)
    }

    public func applyAccessibilitySetting(
        key: AccessibilitySettingKey,
        value: String,
        for context: ToolSessionContext
    ) async throws -> AccessibilitySettingMutationPayload {
        try requireAccessibilityContext(context)
        try AccessibilitySettingsCatalog.validate(
            key: key,
            value: value,
            in: AccessibilitySettingsCatalog.iOS
        )
        let result = Mutex<AccessibilitySettingMutationPayload?>(nil)
        _ = try await context.access.performOrderedMutation(
            label: "tools.accessibility.settings.set"
        ) {
            let previous = try await readSetting(
                key,
                deviceUDID: context.deviceID.nativeIdentifier
            )
            guard previous.supported else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "The accessibility setting is unavailable on this Simulator.",
                    details: [.init(key: "setting", value: key.rawValue)]
                )
            }
            try await setSetting(
                key,
                value: value,
                deviceUDID: context.deviceID.nativeIdentifier
            )
            let current = try await readSetting(
                key,
                deviceUDID: context.deviceID.nativeIdentifier
            )
            guard current.supported, current.value == value else {
                throw TrailError(
                    code: .actionOutcomeUnknown,
                    message: "The accessibility setting could not be confirmed after mutation.",
                    retryable: true,
                    details: [.init(key: "setting", value: key.rawValue)]
                )
            }
            result.withLock { $0 = AccessibilitySettingMutationPayload(
                previous: previous,
                current: current
            ) }
        }
        guard let payload = result.withLock({ $0 }) else {
            throw TrailError(
                code: .internal,
                message: "The accessibility setting mutation omitted its confirmed result."
            )
        }
        return payload
    }

    public func restoreAccessibilitySettings(
        _ settings: [AccessibilitySettingState],
        for context: ToolSessionContext
    ) async throws -> AccessibilitySettingsPayload {
        try requireAccessibilityContext(context)
        try AccessibilitySettingsCatalog.validateRestoreSnapshot(
            settings,
            catalogKeys: AccessibilitySettingsCatalog.iOS.map(\.key)
        )
        _ = try await context.access.performOrderedMutation(
            label: "tools.accessibility.settings.restore"
        ) {
            var originals: [(AccessibilitySettingKey, String)] = []
            do {
                for target in settings where target.supported {
                    guard let targetValue = target.value else { continue }
                    let current = try await readSetting(
                        target.key,
                        deviceUDID: context.deviceID.nativeIdentifier
                    )
                    guard current.supported, let currentValue = current.value else {
                        throw TrailError(
                            code: .capabilityUnavailable,
                            message: "A restorable accessibility setting became unavailable.",
                            details: [.init(key: "setting", value: target.key.rawValue)]
                        )
                    }
                    if currentValue == targetValue { continue }
                    originals.append((target.key, currentValue))
                    try await setSetting(
                        target.key,
                        value: targetValue,
                        deviceUDID: context.deviceID.nativeIdentifier
                    )
                    let confirmed = try await readSetting(
                        target.key,
                        deviceUDID: context.deviceID.nativeIdentifier
                    )
                    guard confirmed.value == targetValue else {
                        throw TrailError(
                            code: .actionOutcomeUnknown,
                            message: "Accessibility settings restore could not be confirmed.",
                            details: [.init(key: "setting", value: target.key.rawValue)]
                        )
                    }
                }
            } catch {
                for original in originals.reversed() {
                    do {
                        try await setSetting(
                            original.0,
                            value: original.1,
                            deviceUDID: context.deviceID.nativeIdentifier
                        )
                    } catch {
                        Self.accessibilityLogger.debug(
                            "Accessibility restore rollback failed setting=\(original.0, privacy: .public) cause=\(error: error)"
                        )
                    }
                }
                throw error
            }
        }
        return try await readSettings(
            mode: .full,
            deviceUDID: context.deviceID.nativeIdentifier
        )
    }

    private func readSettings(
        mode: AccessibilitySettingsReadMode,
        deviceUDID: String
    ) async throws -> AccessibilitySettingsPayload {
        let host = try await readHostSettings(deviceUDID: deviceUDID)
        guard mode == .full else {
            return try AccessibilitySettingsPayload(
                mode: .fast,
                catalog: AccessibilitySettingsCatalog.iOS,
                settings: host
            )
        }
        let guest: [AccessibilitySettingState]
        do {
            let values = try await guestAccessibilitySettingsController.readGuestSettings(
                deviceUDID: deviceUDID
            )
            guest = try Self.guestSettingKeys
                .map { key in
                    if let value = values[key] {
                        return value
                    }
                    return try AccessibilitySettingState(
                        key: key,
                        supported: false,
                        reason: "The guest settings controller omitted this setting."
                    )
                }
        } catch {
            Self.accessibilityLogger.debug(
                "Guest accessibility settings read degraded cause=\(error: error)"
            )
            guest = try Self.guestSettingKeys
                .map {
                    try AccessibilitySettingState(
                        key: $0,
                        supported: false,
                        reason: String(describing: error)
                    )
                }
        }
        let byKey = Dictionary(uniqueKeysWithValues: (host + guest).map { ($0.key, $0) })
        return try AccessibilitySettingsPayload(
            mode: .full,
            catalog: AccessibilitySettingsCatalog.iOS,
            settings: AccessibilitySettingsCatalog.iOS.compactMap { byKey[$0.key] }
        )
    }

    private static let guestSettingKeys = AccessibilitySettingsCatalog.iOS
        .map(\.key)
        .filter { !$0.isFastHostSetting }

    private func readHostSettings(deviceUDID: String) async throws -> [AccessibilitySettingState] {
        var result: [AccessibilitySettingState] = []
        for key in AccessibilitySettingsCatalog.iOS.map(\.key) where key.isFastHostSetting {
            do {
                result.append(try AccessibilitySettingState(
                    key: key,
                    value: try await hostAccessibilitySettingsController.readHostSetting(
                        key,
                        deviceUDID: deviceUDID
                    ),
                    supported: true
                ))
            } catch {
                Self.accessibilityLogger.debug(
                    "Host accessibility setting read degraded setting=\(key, privacy: .public) cause=\(error: error)"
                )
                result.append(try AccessibilitySettingState(
                    key: key,
                    supported: false,
                    reason: String(describing: error)
                ))
            }
        }
        return result
    }

    private func readSetting(
        _ key: AccessibilitySettingKey,
        deviceUDID: String
    ) async throws -> AccessibilitySettingState {
        if key.isFastHostSetting {
            return try AccessibilitySettingState(
                key: key,
                value: try await hostAccessibilitySettingsController.readHostSetting(
                    key,
                    deviceUDID: deviceUDID
                ),
                supported: true
            )
        }
        let values = try await guestAccessibilitySettingsController.readGuestSettings(
            deviceUDID: deviceUDID
        )
        guard let state = values[key] else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The guest settings controller omitted a catalog key."
            )
        }
        return state
    }

    private func setSetting(
        _ key: AccessibilitySettingKey,
        value: String,
        deviceUDID: String
    ) async throws {
        if key.isFastHostSetting {
            try await hostAccessibilitySettingsController.setHostSetting(
                key,
                value: value,
                deviceUDID: deviceUDID
            )
        } else {
            try await guestAccessibilitySettingsController.setGuestSetting(
                key,
                value: value,
                deviceUDID: deviceUDID
            )
        }
    }

    private func requireAccessibilityContext(_ context: ToolSessionContext) throws {
        guard context.deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator Accessibility provider cannot serve this device namespace.",
                details: [
                    .init(key: "providerId", value: providerID),
                    .init(key: "expectedNamespace", value: namespace.rawValue),
                    .init(key: "actualNamespace", value: context.deviceID.namespace.rawValue),
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "sessionId", value: context.sessionID),
                ]
            )
        }
    }
}
