import TrailRuntime

public protocol AccessibilityToolProvider: ToolProvider {
    func accessibilityTree(
        for context: ToolSessionContext
    ) async throws -> AccessibilityTreePayload

    func accessibilityHitTest(
        at point: NormalizedPoint,
        for context: ToolSessionContext
    ) async throws -> AccessibilityHitTestPayload

    func accessibilitySettings(
        mode: AccessibilitySettingsReadMode,
        for context: ToolSessionContext
    ) async throws -> AccessibilitySettingsPayload

    func applyAccessibilitySetting(
        key: AccessibilitySettingKey,
        value: String,
        for context: ToolSessionContext
    ) async throws -> AccessibilitySettingMutationPayload

    func restoreAccessibilitySettings(
        _ settings: [AccessibilitySettingState],
        for context: ToolSessionContext
    ) async throws -> AccessibilitySettingsPayload

    /// Restarts the device's accessibility service when it went silent. The default answers
    /// `capability_unavailable`; the physical iOS provider restarts `axauditd` after the Session's confirmation.
    func restartAccessibilityService(
        for context: ToolSessionContext
    ) async throws -> AccessibilityServiceRestartPayload
}
