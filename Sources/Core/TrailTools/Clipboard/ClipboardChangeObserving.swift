import TrailRuntime

/// A clipboard provider whose device pushes a notice when the clipboard changes (a physical iPhone's pasteboard
/// service), so a view of the clipboard updates on the change instead of on a timer.
///
/// Optional: a provider without it has no change signal. A signal carries no value, only "read again": it may fire
/// for a change that leaves the text the same (an image copied), but it must not miss one the read would see.
public protocol ClipboardChangeObserving: ClipboardToolProvider {
    /// Signals until the stream is dropped or its consumer is cancelled, which closes whatever the provider holds
    /// open on the device for it. The stream ends with its source (a lost connection).
    func clipboardChanges(for context: ToolSessionContext) async throws -> AsyncStream<Void>
}

public extension TrailToolbox {
    /// Opens the provider's clipboard change signal. A provider without one answers `capability_unavailable`.
    func observeClipboardChanges(using access: DeviceSessionAccess) async throws -> AsyncStream<Void> {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try provider(for: context)
        guard let observing = provider as? any ClipboardChangeObserving else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not signal clipboard changes.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "capability", value: ToolCapabilityID.clipboard.rawValue),
                    .init(key: "operation", value: "observe"),
                ]
            )
        }
        return try await observing.clipboardChanges(for: context)
    }
}
