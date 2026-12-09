import TrailRuntime

/// A provider that can tell when an application's data folder may have changed, so the App Data
/// observation reads its sources, the open source and the open table again on a platform signal
/// instead of on a timer.
///
/// Optional: an App Data provider without it is observed on the observation's safety interval. A
/// signal carries no value, only "read again"; it may fire for files no source comes from (the
/// reader drops equal values), but it must not miss a change the read would see.
public protocol AppDataChangeObserving: AppDataToolProvider {
    /// Signals until the stream is dropped or its consumer is cancelled, which releases whatever
    /// the provider holds for it. A signal must not cost a device round trip. `sourceID` names
    /// the one source the observer reads (its content), nil for the source list: a source the
    /// platform cannot signal may add its own cadence for that observer only.
    func appDataChanges(
        applicationID: String,
        sourceID: String?,
        for context: ToolSessionContext
    ) async throws -> AsyncStream<Void>
}

public extension TrailToolbox {
    /// Opens the provider's App Data change signal for `applicationID`. A provider without one
    /// answers `capability_unavailable`: the observer then re-reads on its safety interval only.
    func observeAppDataChanges(
        applicationID: String,
        sourceID: String? = nil,
        using access: DeviceSessionAccess
    ) async throws -> AsyncStream<Void> {
        try AppDataContract.validateApplicationID(applicationID)
        let context = ToolSessionContext(access: access)
        let provider = try provider(for: context)
        guard let observing = provider as? any AppDataChangeObserving else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not signal App Data changes.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "capability", value: ToolCapabilityID.appData.rawValue),
                    .init(key: "operation", value: "observe"),
                ]
            )
        }
        return try await observing.appDataChanges(applicationID: applicationID, sourceID: sourceID, for: context)
    }
}
