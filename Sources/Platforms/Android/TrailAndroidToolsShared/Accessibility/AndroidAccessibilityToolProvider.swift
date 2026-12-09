import Synchronization
import TrailAndroidShared
import TrailRuntime
import TrailTools

package extension AndroidToolsBacking {
    func accessibilityTree(
        for context: ToolSessionContext,
    ) async throws -> AccessibilityTreePayload {
        try validate(context)
        let snapshot = try await context.access.withPlatformConnection(
            as: (any AndroidRunnerAccessibilityToolsConnection).self,
        ) { connection in
            try await connection.captureAccessibilityTree(
                maximumNodeCount: AccessibilityLimits.maximumNodeCount,
                maximumDepth: AccessibilityLimits.maximumDepth,
            )
        }
        let nodes = try snapshot.nodes.map(Self.accessibilityNode)
        return try AccessibilityTreePayload(
            geometry: snapshot.geometry,
            nodes: nodes,
            applicationID: snapshot.applicationID,
            truncationReason: snapshot.truncationReason
        )
    }

    func accessibilityHitTest(
        at point: NormalizedPoint,
        for context: ToolSessionContext,
    ) async throws -> AccessibilityHitTestPayload {
        try validate(context)
        let hit = try await context.access.withPlatformConnection(
            as: (any AndroidRunnerAccessibilityToolsConnection).self,
        ) { connection in
            try await connection.hitTestAccessibility(
                at: point,
                maximumNodeCount: AccessibilityLimits.maximumNodeCount,
                maximumDepth: AccessibilityLimits.maximumDepth,
            )
        }
        return try AccessibilityHitTestPayload(
            geometry: hit.geometry,
            node: hit.node.map(Self.accessibilityNode),
        )
    }

    func accessibilitySettings(
        mode: AccessibilitySettingsReadMode,
        for context: ToolSessionContext,
    ) async throws -> AccessibilitySettingsPayload {
        try validate(context)
        let resolved = try await accessibilitySettingsController(for: context)
        let payload = try await resolved.controller.read(mode: mode)
        try await confirmInstance(resolved.instance, for: context)
        return payload
    }

    func applyAccessibilitySetting(
        key: AccessibilitySettingKey,
        value: String,
        for context: ToolSessionContext,
    ) async throws -> AccessibilitySettingMutationPayload {
        try validate(context)
        // The value is checked against the steps this device offers, read with the snapshot.
        try AndroidAccessibilitySettingsController.requirePlatformKey(key)
        try await confirmDeviceChange(
            effect: .accessibilitySettingsChange,
            summary: "Changes an accessibility setting of this Android device until the Session ends; "
                + "Trail then puts it back as it was.",
            for: context
        )
        let resolved = try await accessibilitySettingsController(for: context)
        let scope = Self.accessibilitySettingsScope(for: context)
        let result = Mutex<AccessibilitySettingMutationPayload?>(nil)
        _ = try await context.access.performOrderedMutation(
            label: "tools.accessibility.settings.set",
        ) {
            // Read from the device now: the ledger keeps the first original of the key, so a second
            // change never overwrites what the device had before Trail.
            let snapshot = try await resolved.controller.captureNativeSetting(key)
            try await recordDeviceRestore(
                .androidAccessibility(key.rawValue),
                original: snapshot.ledgerRestore,
                for: context
            )
            await accessibilitySettingsRestoreStore.preserveIfAbsent(snapshot, for: scope)
            let payload = try await resolved.controller.setAndConfirm(
                key: key,
                value: value,
                previousSnapshot: snapshot,
            )
            result.withLock { $0 = payload }
        }
        guard let payload = result.withLock({ $0 }) else {
            throw TrailError(
                code: .internal,
                message: "The Android accessibility setting mutation omitted its confirmed result.",
            )
        }
        try await confirmInstance(resolved.instance, for: context)
        return payload
    }

    func restoreAccessibilitySettings(
        _ settings: [AccessibilitySettingState],
        for context: ToolSessionContext,
    ) async throws -> AccessibilitySettingsPayload {
        try validate(context)
        try AccessibilitySettingsCatalog.validateRestoreSnapshot(
            settings,
            catalogKeys: AndroidAccessibilitySettingsController.platformKeys,
        )
        try await confirmDeviceChange(
            effect: .accessibilitySettingsChange,
            summary: "Puts the accessibility settings of this Android device back to the snapshot the caller saved.",
            for: context
        )
        let resolved = try await accessibilitySettingsController(for: context)
        let scope = Self.accessibilitySettingsScope(for: context)
        _ = try await context.access.performOrderedMutation(
            label: "tools.accessibility.settings.restore",
        ) {
            var rollbackSnapshots: [AndroidAccessibilityNativeSettingSnapshot] = []
            var restoredKeys: Set<AccessibilitySettingKey> = []
            do {
                for target in settings where target.supported {
                    guard let targetValue = target.value else { continue }
                    let current = try await resolved.controller.captureNativeSetting(target.key)
                    guard let original = await accessibilitySettingsRestoreStore.snapshot(
                        for: target.key,
                        in: scope,
                    ) else {
                        guard current.semanticState.value == targetValue else {
                            throw TrailError(
                                code: .capabilityUnavailable,
                                message:
                                "The Session has no exact native snapshot for this accessibility setting.",
                                details: [.init(key: "setting", value: target.key.rawValue)],
                            )
                        }
                        continue
                    }
                    guard original.semanticState.value == targetValue else {
                        throw TrailError(
                            code: .invalidArgument,
                            message:
                            "The requested accessibility restore value does not match the Session snapshot.",
                            details: [
                                .init(key: "setting", value: target.key.rawValue),
                                .init(key: "snapshotValue", value: original.semanticState.value ?? "unsupported"),
                                .init(key: "requestedValue", value: targetValue),
                            ],
                        )
                    }
                    if current != original {
                        rollbackSnapshots.append(current)
                        _ = try await resolved.controller.restoreNativeSetting(original)
                    }
                    restoredKeys.insert(target.key)
                }
            } catch {
                for rollback in rollbackSnapshots.reversed() {
                    do {
                        _ = try await resolved.controller.restoreNativeSetting(rollback)
                    } catch {
                        AndroidAccessibilityToolLog.native.debug(
                            "Accessibility restore rollback failed.",
                            [
                                "setting": .public(rollback.key),
                                "cause": .error(error),
                            ]
                        )
                    }
                }
                throw error
            }
            await accessibilitySettingsRestoreStore.remove(keys: restoredKeys, from: scope)
        }
        let payload = try await resolved.controller.read(mode: .full)
        try await confirmInstance(resolved.instance, for: context)
        return payload
    }
}

package extension AndroidToolsBacking {
    /// Capability entries owned by the assistive Accessibility and Clipboard slice.
    ///
    /// Runner-backed operations are advertised only when this exact Session connection implements
    /// their nominal protocols. Settings additionally require resolved ADB host tooling.
    func accessibilityClipboardCapabilities(
        accessibilityReady: Bool,
        clipboardReady: Bool,
        clipboardWriteReady: Bool,
    ) -> [ToolCapabilityAvailability] {
        // The settings catalog lists only what Android has (iOS-only settings are absent, not
        // partial), so ADB alone decides whether settings are ready.
        let settingsStatus: ToolCapabilityStatus = adbExecutablePath == nil ? .unavailable : .ready
        let settingsDiagnostic: SafeDiagnostic? =
            adbExecutablePath == nil
                ? hostToolDiagnostic
                ?? SafeDiagnostic(
                    code: "android_adb_unavailable",
                    message: "ADB is unavailable for Android accessibility settings.",
                )
                : nil
        let accessibilityDiagnostic: SafeDiagnostic? =
            !accessibilityReady
                ? SafeDiagnostic(
                    code: "android_accessibility_runner_unavailable",
                    message:
                    "This Android Session connection does not expose the Runner accessibility capability.",
                )
                : adbExecutablePath == nil
                ? SafeDiagnostic(
                    code: "android_accessibility_settings_unavailable",
                    message: "The assistive tree is ready, but Android accessibility settings require ADB.",
                )
                : nil
        let runnerAccessibilityDiagnostic = SafeDiagnostic(
            code: "android_accessibility_runner_unavailable",
            message: "The active Android Session does not expose assistive tree operations.",
        )
        let clipboardRunnerDiagnostic = SafeDiagnostic(
            code: "android_clipboard_runner_unavailable",
            message: "The active Android Session does not expose the Runner clipboard capability.",
        )
        let clipboardWriteDiagnostic = SafeDiagnostic(
            code: "android_clipboard_write_unavailable",
            message:
            "The active Android Session did not prove a bounded Runner clipboard write path. Android 12 or newer is required.",
        )
        let accessibilityStatus: ToolCapabilityStatus =
            !accessibilityReady && adbExecutablePath == nil
                ? .unavailable
                : accessibilityReady && adbExecutablePath != nil ? .ready : .degraded
        let effectiveClipboardWriteReady = clipboardReady && clipboardWriteReady
        let clipboardStatus: ToolCapabilityStatus =
            !clipboardReady ? .unavailable : effectiveClipboardWriteReady ? .ready : .degraded
        let clipboardDiagnostic: SafeDiagnostic? =
            !clipboardReady
                ? clipboardRunnerDiagnostic
                : effectiveClipboardWriteReady ? nil : clipboardWriteDiagnostic

        return [
            ToolCapabilityAvailability(
                id: .accessibility,
                status: accessibilityStatus,
                operations: [
                    .init(
                        id: "hitTest",
                        status: accessibilityReady ? .ready : .unavailable,
                        diagnostic: accessibilityReady ? nil : runnerAccessibilityDiagnostic,
                    ),
                    .init(id: "settings.read", status: settingsStatus, diagnostic: settingsDiagnostic),
                    .init(id: "settings.restore", status: settingsStatus, diagnostic: settingsDiagnostic),
                    .init(id: "settings.set", status: settingsStatus, diagnostic: settingsDiagnostic),
                    .init(
                        id: "tree",
                        status: accessibilityReady ? .ready : .unavailable,
                        diagnostic: accessibilityReady ? nil : runnerAccessibilityDiagnostic,
                    ),
                ],
                diagnostic: accessibilityDiagnostic,
            ),
            ToolCapabilityAvailability(
                id: .clipboard,
                status: clipboardStatus,
                operations: [
                    .init(
                        id: "read",
                        status: clipboardReady ? .ready : .unavailable,
                        diagnostic: clipboardReady ? nil : clipboardRunnerDiagnostic,
                    ),
                    .init(
                        id: "write",
                        status: effectiveClipboardWriteReady ? .ready : .unavailable,
                        diagnostic: effectiveClipboardWriteReady ? nil : clipboardDiagnostic,
                    ),
                ],
                diagnostic: clipboardDiagnostic,
            ),
        ]
    }

    private func accessibilitySettingsController(
        for context: ToolSessionContext,
    ) async throws -> (
        controller: AndroidAccessibilitySettingsController,
        instance: AndroidRunningInstance
    ) {
        guard let adbPath = adbExecutablePath else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "ADB is unavailable for Android accessibility settings.",
                details: [
                    .init(key: "capability", value: ToolCapabilityID.accessibility.rawValue),
                    .init(key: "operation", value: "settings"),
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                ],
                causes: [.hostTransportUnavailable],
            )
        }
        let instance = try await requireInstance(for: context)
        return (
            controller: AndroidAccessibilitySettingsController(
                adbPath: adbPath,
                executor: commandExecutor,
                commandTimeoutNanoseconds: max(1, policy.commandTimeoutNanoseconds),
                instance: instance,
            ),
            instance: instance,
        )
    }

    private static func accessibilitySettingsScope(
        for context: ToolSessionContext,
    ) -> AndroidAccessibilitySettingsScope {
        AndroidAccessibilitySettingsScope(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
        )
    }

    private static func accessibilityNode(
        _ source: AndroidRunnerAccessibilityNode,
    ) throws -> AccessibilityNode {
        try AccessibilityNode(
            index: source.index,
            parentIndex: source.parentIndex,
            depth: source.depth,
            role: source.role,
            subrole: source.subrole,
            label: source.label,
            identifier: source.identifier,
            value: source.value,
            help: source.help,
            placeholder: source.placeholder,
            roleDescription: source.roleDescription,
            frameInScreenPoints: source.frameInScreenPoints,
            enabled: source.enabled,
            focused: source.focused,
            selected: source.selected,
            traitsRaw: source.traitsRaw,
            secure: source.secure,
            heading: source.heading,
            checkable: source.checkable,
            checked: source.checked,
            applicationID: source.packageName,
            nativeRole: source.className,
        )
    }
}

private enum AndroidAccessibilityToolLog {
    static let native = TrailLogger(.android, "accessibility")
}
