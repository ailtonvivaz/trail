public extension TrailClient {
    /// The canonical accessibility tree. `applicationID` keeps only the elements
    /// that bundle identifier or package owns; `nil` keeps the whole screen. `include` keeps the
    /// layers the lean default leaves out: keyboard, off screen, system chrome.
    func captureAccessibilityTree(
        deviceID: String,
        detail: AccessibilityTreeDetail = .standard,
        applicationID: String? = nil,
        include: Set<AccessibilityTreeLayer> = []
    ) async throws -> AccessibilityTreeResult {
        try validateOperationIdentity(deviceID: deviceID)
        if let applicationID, applicationID.isEmpty || applicationID.utf8.count > 255 {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Accessibility tree application filter must be a non-empty identifier."
            )
        }
        return try await withEnsuredHostWire { wire in
            try await wire.captureAccessibilityTree(
                deviceID: deviceID,
                detail: detail,
                applicationID: applicationID,
                include: include,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    func accessibilityHitTest(
        deviceID: String,
        point: NormalizedPoint
    ) async throws -> AccessibilityHitTestResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.accessibilityHitTest(
                deviceID: deviceID,
                point: point,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    func accessibilitySettings(
        deviceID: String,
        mode: AccessibilitySettingsReadMode = .full
    ) async throws -> AccessibilitySettingsResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.readAccessibilitySettings(
                deviceID: deviceID,
                mode: mode,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    func applyAccessibilitySetting(
        deviceID: String,
        key: AccessibilitySettingKey,
        value: String
    ) async throws -> AccessibilitySettingMutationResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.applyAccessibilitySetting(
                deviceID: deviceID,
                key: key,
                value: value,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    /// Restarts the device's accessibility service when it went silent: a physical
    /// iPhone's `axauditd`; any other device fails `capability_unavailable`. Needs the person's yes for the
    /// Session: the call fails `confirmation_required`, nothing killed, unless it runs inside
    /// `TrailCallConfirmation.$isConfirmed.withValue(true)`.
    func restartAccessibilityService(deviceID: String) async throws -> AccessibilityServiceRestartResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.restartAccessibilityService(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    func restoreAccessibilitySettings(
        deviceID: String,
        settings: [AccessibilitySettingState]
    ) async throws -> AccessibilitySettingsResult {
        try validateOperationIdentity(deviceID: deviceID)
        let keys = settings.map(\.key)
        guard !keys.isEmpty, AccessibilitySettingKey.isCanonical(keys) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Accessibility restore requires one full settings snapshot of the device."
            )
        }
        return try await withEnsuredHostWire { wire in
            try await wire.restoreAccessibilitySettings(
                deviceID: deviceID,
                settings: settings,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }
}
