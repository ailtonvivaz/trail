import TrailRuntime

public protocol ClipboardToolProvider: ToolProvider {
    func readClipboard(for context: ToolSessionContext) async throws -> String
    func writeClipboard(_ text: String, for context: ToolSessionContext) async throws
}

public extension TrailToolbox {
    func readClipboard(using access: DeviceSessionAccess) async throws -> ClipboardReadResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let text = try await clipboardProvider(for: context).readClipboard(for: context)
        try ClipboardContract.validate(text: text)
        try Task.checkCancellation()
        return ClipboardReadResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            text: text
        )
    }

    func writeClipboard(
        _ text: String,
        using access: DeviceSessionAccess
    ) async throws -> ClipboardWriteResult {
        try ClipboardContract.validate(text: text)
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try clipboardProvider(for: context)
        _ = try await access.performOrderedMutation(label: "tools.clipboard.write") {
            try await provider.writeClipboard(text, for: context)
        }
        return ClipboardWriteResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            byteCount: text.utf8.count
        )
    }

    private func clipboardProvider(
        for context: ToolSessionContext
    ) throws -> any ClipboardToolProvider {
        let provider = try provider(for: context)
        guard let clipboardProvider = provider as? any ClipboardToolProvider else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not implement clipboard access.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "capability", value: ToolCapabilityID.clipboard.rawValue),
                ]
            )
        }
        return clipboardProvider
    }
}
