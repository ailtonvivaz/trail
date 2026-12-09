import TrailRuntime

public extension TrailToolbox {
    /// The canonical accessibility tree (`AccessibilityTreeBuilder`), the same for the API, CLI,
    /// MCP and Desktop.
    func accessibilityTree(
        options: AccessibilityTreeOptions = .standard,
        using access: DeviceSessionAccess
    ) async throws -> AccessibilityTreeResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try accessibilityProvider(for: context)
        let payload = try await provider.accessibilityTree(for: context)
        try Task.checkCancellation()
        return AccessibilityTreeResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            document: AccessibilityTreeBuilder.document(
                from: payload,
                namespace: context.deviceID.namespace,
                options: options
            )
        )
    }

    func accessibilityHitTest(
        at point: NormalizedPoint,
        using access: DeviceSessionAccess
    ) async throws -> AccessibilityHitTestResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try accessibilityProvider(for: context)
        let payload = try await provider.accessibilityHitTest(at: point, for: context)
        try Task.checkCancellation()
        return AccessibilityHitTestResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            point: point,
            geometry: payload.geometry,
            node: payload.node
        )
    }

    func accessibilitySettings(
        mode: AccessibilitySettingsReadMode = .full,
        using access: DeviceSessionAccess
    ) async throws -> AccessibilitySettingsResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let payload = try await accessibilityProvider(for: context).accessibilitySettings(
            mode: mode,
            for: context
        )
        try Task.checkCancellation()
        return AccessibilitySettingsResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            mode: payload.mode,
            catalog: payload.catalog,
            settings: payload.settings
        )
    }

    func applyAccessibilitySetting(
        key: AccessibilitySettingKey,
        value: String,
        using access: DeviceSessionAccess
    ) async throws -> AccessibilitySettingMutationResult {
        // The platform's catalog (its keys and steps) is the provider's; it validates the value.
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let payload = try await accessibilityProvider(for: context).applyAccessibilitySetting(
            key: key,
            value: value,
            for: context
        )
        try Task.checkCancellation()
        return AccessibilitySettingMutationResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            previous: payload.previous,
            current: payload.current
        )
    }

    func restoreAccessibilitySettings(
        _ settings: [AccessibilitySettingState],
        using access: DeviceSessionAccess
    ) async throws -> AccessibilitySettingsResult {
        try AccessibilitySettingsCatalog.validateRestoreSnapshot(settings)
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let payload = try await accessibilityProvider(for: context).restoreAccessibilitySettings(
            settings,
            for: context
        )
        try Task.checkCancellation()
        return AccessibilitySettingsResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            mode: payload.mode,
            catalog: payload.catalog,
            settings: payload.settings
        )
    }

    /// Restarts the device's accessibility service; the provider asks for confirmation itself.
    func restartAccessibilityService(
        using access: DeviceSessionAccess
    ) async throws -> AccessibilityServiceRestartResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let payload = try await accessibilityProvider(for: context).restartAccessibilityService(for: context)
        try Task.checkCancellation()
        return AccessibilityServiceRestartResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            recovered: payload.recovered,
            elapsedMilliseconds: payload.elapsedMilliseconds
        )
    }

    private func accessibilityProvider(
        for context: ToolSessionContext
    ) throws -> any AccessibilityToolProvider {
        let provider = try provider(for: context)
        guard let accessibilityProvider = provider as? any AccessibilityToolProvider else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not implement accessibility inspection.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "namespace", value: context.deviceID.namespace.rawValue),
                    .init(key: "capability", value: ToolCapabilityID.accessibility.rawValue),
                ]
            )
        }
        return accessibilityProvider
    }
}
