import TrailRuntime

/// A screen reader provider that can tell when the reader said something new (or its cursor
/// moved), so the speech and cursor observations read the journal from their mark on a signal
/// instead of on a timer.
///
/// Optional: a provider without it is followed on the follower's safety interval. A signal carries
/// no value, only "read again"; it may fire with nothing new for the reader (the read returns no
/// phrase), but it must not miss a phrase the read would see.
public protocol ScreenReaderSpeechChangeObserving: ScreenReaderToolProvider {
    /// Signals until the stream is dropped or its consumer is cancelled; ends with its source
    /// (a Runner generation, a helper process), and the observer opens it again.
    func screenReaderSpeechChanges(for context: ToolSessionContext) async throws -> AsyncStream<Void>
}

public extension TrailToolbox {
    /// Opens the provider's speech change signal. A provider without one answers
    /// `capability_unavailable`: the follower then reads on its safety interval only.
    func observeScreenReaderSpeechChanges(using access: DeviceSessionAccess) async throws -> AsyncStream<Void> {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try screenReaderProvider(for: context)
        guard let observing = provider as? any ScreenReaderSpeechChangeObserving else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not signal screen reader speech.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "capability", value: ToolCapabilityID.screenReader.rawValue),
                    .init(key: "operation", value: "observe"),
                ]
            )
        }
        return try await observing.screenReaderSpeechChanges(for: context)
    }
}
