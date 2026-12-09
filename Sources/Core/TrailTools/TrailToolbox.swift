import Foundation
import TrailRuntime

/// Session-scoped context received by every native Tool provider.
public struct ToolSessionContext: Sendable {
    public let access: DeviceSessionAccess

    public init(access: DeviceSessionAccess) {
        self.access = access
    }

    public var deviceID: DeviceID { access.deviceID }
    public var sessionID: String { access.sessionID }
    public var generation: UInt64 { access.generation }
}

/// Native, statically composed Tool implementation for one device namespace.
public protocol ToolProvider: Sendable {
    var providerID: String { get }
    var namespace: DeviceNamespace { get }

    func capabilities(
        for context: ToolSessionContext
    ) async throws -> [ToolCapabilityAvailability]
}

/// Immutable dispatch table for native Tool providers.
///
/// Providers are fixed at composition time. TrailToolbox intentionally provides neither runtime
/// registration nor a generic operation executor.
public struct TrailToolbox: Sendable {
    private let providersByNamespace: [DeviceNamespace: any ToolProvider]
    let locationStateStore: LocationAppliedStateStore

    public init(providers: [any ToolProvider]) throws {
        try self.init(
            providers: providers,
            locationStateStore: LocationAppliedStateStore()
        )
    }

    package init(
        providers: [any ToolProvider],
        locationStateStore: LocationAppliedStateStore
    ) throws {
        var indexed: [DeviceNamespace: any ToolProvider] = [:]
        var providerIDs: [String: DeviceNamespace] = [:]
        for provider in providers {
            let providerID = provider.providerID
            let canonicalProviderID = providerID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !canonicalProviderID.isEmpty, canonicalProviderID == providerID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Tool provider ID must be non-empty and trimmed.",
                    details: [
                        .init(key: "field", value: "providerId"),
                        .init(key: "namespace", value: provider.namespace.rawValue),
                    ]
                )
            }

            if let existingNamespace = providerIDs[providerID] {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Tool provider IDs must be unique.",
                    details: [
                        .init(key: "providerId", value: providerID),
                        .init(key: "existingNamespace", value: existingNamespace.rawValue),
                        .init(key: "duplicateNamespace", value: provider.namespace.rawValue),
                    ]
                )
            }

            if let existing = indexed[provider.namespace] {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Only one Tool provider is allowed per device namespace.",
                    details: [
                        .init(key: "namespace", value: provider.namespace.rawValue),
                        .init(key: "existingProviderId", value: existing.providerID),
                        .init(key: "duplicateProviderId", value: provider.providerID),
                    ]
                )
            }
            indexed[provider.namespace] = provider
            providerIDs[providerID] = provider.namespace
        }
        providersByNamespace = indexed
        self.locationStateStore = locationStateStore
    }

    public func capabilities(
        using access: DeviceSessionAccess
    ) async throws -> ToolCapabilityReport {
        try Task.checkCancellation()

        let context = ToolSessionContext(access: access)
        let provider = try provider(for: context)

        let capabilities = try await provider.capabilities(for: context)
        try Task.checkCancellation()
        try Self.validate(
            providerID: provider.providerID,
            capabilities: capabilities
        )
        return ToolCapabilityReport(
            providerID: provider.providerID,
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            capabilities: capabilities
        )
    }

    /// Reads a finite, typed backfill from the Logs Tool for this exact Session generation.
    ///
    /// Entry ordering intentionally remains the provider's source order. Log chronology is a
    /// platform concern (and timestamps can be incomplete or incomparable), so this boundary
    /// never sorts, deduplicates, normalizes, or regenerates a raw source line.
    public func readLogBackfill(
        _ request: LogBackfillRequest,
        using access: DeviceSessionAccess
    ) async throws -> LogBackfillResult {
        try Task.checkCancellation()

        let context = ToolSessionContext(access: access)
        let provider = try provider(for: context)
        guard let logsProvider = provider as? any LogsToolProvider else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not implement log backfill.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "namespace", value: context.deviceID.namespace.rawValue),
                    .init(key: "capability", value: ToolCapabilityID.logs.rawValue),
                    .init(key: "operation", value: "backfill"),
                ]
            )
        }

        let payload = try await logsProvider.readLogBackfill(request, for: context)
        try Task.checkCancellation()
        try Self.validate(
            logBackfill: payload,
            request: request,
            providerID: provider.providerID
        )

        return LogBackfillResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            request: request,
            entries: payload.entries.filter { !ReactNativeOwnershipMarker.isMarker($0.message) },
            truncated: payload.truncated,
            droppedLineCount: payload.droppedLineCount,
            diagnostics: payload.diagnostics,
            coverageStart: payload.coverageStart
        )
    }

    /// Opens a forward-only producer bound to this exact Session generation. Trail's own React
    /// Native ownership markers are left out.
    public func followLogs(
        _ request: LogFollowRequest,
        using access: DeviceSessionAccess
    ) async throws -> LogFollowProviderSubscription {
        let subscription = try await followLogsIncludingOwnershipMarkers(request, using: access)
        let events = AsyncThrowingStream<LogFollowProviderEvent, any Error> { continuation in
            let pump = Task {
                do {
                    for try await event in subscription.events {
                        if case let .entry(entry) = event, ReactNativeOwnershipMarker.isMarker(entry.message) { continue }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in pump.cancel() }
        }
        return LogFollowProviderSubscription(events: events) { await subscription.close() }
    }

    /// The device's log as the provider gives it, markers included: what a log challenge reads.
    func followLogsIncludingOwnershipMarkers(
        _ request: LogFollowRequest,
        using access: DeviceSessionAccess
    ) async throws -> LogFollowProviderSubscription {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try provider(for: context)
        guard let logsProvider = provider as? any LogsToolProvider else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not implement log follow.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "namespace", value: context.deviceID.namespace.rawValue),
                    .init(key: "capability", value: ToolCapabilityID.logs.rawValue),
                    .init(key: "operation", value: "follow"),
                ]
            )
        }
        let subscription = try await logsProvider.followLogs(request, for: context)
        do {
            try Task.checkCancellation()
            return subscription
        } catch {
            await subscription.close()
            throw error
        }
    }

    public func samplePerformance(
        _ request: PerformanceSampleRequest,
        using access: DeviceSessionAccess
    ) async throws -> PerformanceSample {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try provider(for: context)
        guard let performanceProvider = provider as? any PerformanceToolProvider else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The selected Tools provider does not implement performance sampling.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "capability", value: ToolCapabilityID.performance.rawValue),
                    .init(key: "operation", value: "sample"),
                ]
            )
        }
        let sample = try await performanceProvider.samplePerformance(
            request,
            for: context
        )
        try Task.checkCancellation()
        guard sample.deviceID == context.deviceID,
              sample.sessionID == context.sessionID,
              sample.generation == context.generation
        else {
            throw TrailError(
                code: .internal,
                message: "The performance provider returned a sample for a different Session.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "expectedDeviceId", value: context.deviceID.rawValue),
                    .init(key: "actualDeviceId", value: sample.deviceID.rawValue),
                    .init(key: "expectedSessionId", value: context.sessionID),
                    .init(key: "actualSessionId", value: sample.sessionID),
                    .init(key: "expectedGeneration", value: String(context.generation)),
                    .init(key: "actualGeneration", value: String(sample.generation)),
                ]
            )
        }
        return sample
    }

    /// Shared static dispatch seam for domain-specific `TrailToolbox` extensions.
    ///
    /// A new Tool slice adds its operation in its own domain file and resolves the same provider
    /// through this method. It must not inspect the provider table or create another registry.
    func provider(for context: ToolSessionContext) throws -> any ToolProvider {
        guard let provider = provider(namespace: context.deviceID.namespace) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "No Tool provider is available for this device namespace.",
                details: [
                    .init(key: "namespace", value: context.deviceID.namespace.rawValue)
                ]
            )
        }
        return provider
    }

    /// The provider of a namespace without a Session, for static facts about it (no device I/O).
    func provider(namespace: DeviceNamespace) -> (any ToolProvider)? {
        providersByNamespace[namespace]
    }

    private static func validate(
        providerID: String,
        capabilities: [ToolCapabilityAvailability]
    ) throws {
        var capabilityIDs: Set<ToolCapabilityID> = []

        for capability in capabilities {
            guard capabilityIDs.insert(capability.id).inserted else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Tool provider returned duplicate capability IDs.",
                    details: [
                        .init(key: "providerId", value: providerID),
                        .init(key: "capability", value: capability.id.rawValue),
                    ]
                )
            }

            guard !capability.operations.isEmpty else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Tool provider returned a capability without operations.",
                    details: [
                        .init(key: "providerId", value: providerID),
                        .init(key: "capability", value: capability.id.rawValue),
                        .init(key: "field", value: "operations"),
                    ]
                )
            }

            var operationIDs: Set<String> = []
            for operation in capability.operations {
                let canonicalOperationID = operation.id.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                guard !canonicalOperationID.isEmpty, canonicalOperationID == operation.id else {
                    throw TrailError(
                        code: .invalidArgument,
                        message: "Tool provider returned a non-canonical operation ID.",
                        details: [
                            .init(key: "providerId", value: providerID),
                            .init(key: "capability", value: capability.id.rawValue),
                            .init(key: "field", value: "operationId"),
                        ]
                    )
                }

                if operation.status != .ready {
                    guard operation.diagnostic != nil else {
                        throw TrailError(
                            code: .invalidArgument,
                            message: "Non-ready Tool operations must include a diagnostic.",
                            details: [
                                .init(key: "providerId", value: providerID),
                                .init(key: "capability", value: capability.id.rawValue),
                                .init(key: "operationId", value: operation.id),
                                .init(key: "field", value: "diagnostic"),
                            ]
                        )
                    }
                }

                guard operationIDs.insert(operation.id).inserted else {
                    throw TrailError(
                        code: .invalidArgument,
                        message: "Tool provider returned duplicate operation IDs.",
                        details: [
                            .init(key: "providerId", value: providerID),
                            .init(key: "capability", value: capability.id.rawValue),
                            .init(key: "operationId", value: operation.id),
                        ]
                    )
                }
            }

            let operationStatuses = capability.operations.map(\.status)
            let expectedStatus: ToolCapabilityStatus
            if operationStatuses.allSatisfy({ $0 == .ready }) {
                expectedStatus = .ready
            } else if operationStatuses.allSatisfy({ $0 == .unavailable }) {
                expectedStatus = .unavailable
            } else {
                expectedStatus = .degraded
            }

            guard capability.status == expectedStatus else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Tool capability status does not match its operation statuses.",
                    details: [
                        .init(key: "providerId", value: providerID),
                        .init(key: "capability", value: capability.id.rawValue),
                        .init(key: "expectedStatus", value: expectedStatus.rawValue),
                        .init(key: "actualStatus", value: capability.status.rawValue),
                    ]
                )
            }

            if capability.status != .ready {
                guard capability.diagnostic != nil else {
                    throw TrailError(
                        code: .invalidArgument,
                        message: "Non-ready Tool capabilities must include a diagnostic.",
                        details: [
                            .init(key: "providerId", value: providerID),
                            .init(key: "capability", value: capability.id.rawValue),
                            .init(key: "field", value: "diagnostic"),
                        ]
                    )
                }
            }
        }
    }

    private static func validate(
        logBackfill payload: LogBackfillProviderPayload,
        request: LogBackfillRequest,
        providerID: String
    ) throws {
        guard payload.entries.count <= request.limit else {
            throw TrailError(
                code: .invalidArgument,
                message: "Log provider returned more entries than the requested limit.",
                details: [
                    .init(key: "providerId", value: providerID),
                    .init(key: "field", value: "entries"),
                    .init(key: "limit", value: String(request.limit)),
                    .init(key: "actualCount", value: String(payload.entries.count)),
                ]
            )
        }

        guard payload.droppedLineCount >= 0 else {
            throw TrailError(
                code: .invalidArgument,
                message: "Log provider returned a negative dropped line count.",
                details: [
                    .init(key: "providerId", value: providerID),
                    .init(key: "field", value: "droppedLineCount"),
                ]
            )
        }

        let hasDroppedLines = payload.droppedLineCount > 0
        guard payload.truncated == hasDroppedLines else {
            throw TrailError(
                code: .invalidArgument,
                message: "Log provider truncation metadata is inconsistent with its dropped count.",
                details: [
                    .init(key: "providerId", value: providerID),
                    .init(key: "field", value: "truncated"),
                    .init(key: "truncated", value: String(payload.truncated)),
                    .init(key: "droppedLineCount", value: String(payload.droppedLineCount)),
                ]
            )
        }

        guard payload.diagnostics.count <= LogBackfillLimits.maximumDiagnostics else {
            throw TrailError(
                code: .invalidArgument,
                message: "Log provider returned too many diagnostics.",
                details: [
                    .init(key: "providerId", value: providerID),
                    .init(key: "field", value: "diagnostics"),
                    .init(key: "maximum", value: String(LogBackfillLimits.maximumDiagnostics)),
                    .init(key: "actualCount", value: String(payload.diagnostics.count)),
                ]
            )
        }

        var aggregateRawBytes = 0
        for (index, entry) in payload.entries.enumerated() {
            if index.isMultiple(of: 32) {
                try Task.checkCancellation()
            }
            try validate(entry: entry, index: index, providerID: providerID)

            let rawBytes = entry.raw.lengthOfBytes(using: .utf8)
            guard aggregateRawBytes <= LogBackfillLimits.maximumAggregateRawBytes - rawBytes
            else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Log provider returned more raw log bytes than the aggregate limit.",
                    details: [
                        .init(key: "providerId", value: providerID),
                        .init(key: "field", value: "aggregateRawBytes"),
                        .init(
                            key: "maximumBytes",
                            value: String(LogBackfillLimits.maximumAggregateRawBytes)
                        ),
                        .init(key: "accumulatedBytes", value: String(aggregateRawBytes)),
                        .init(key: "nextEntryBytes", value: String(rawBytes)),
                    ]
                )
            }
            aggregateRawBytes += rawBytes
        }
    }

    private static func validate(
        entry: LogEntry,
        index: Int,
        providerID: String
    ) throws {
        guard !entry.raw.isEmpty else {
            throw logEntryError(
                providerID: providerID,
                index: index,
                field: "raw",
                message: "Log provider returned an empty raw line."
            )
        }
        try validateByteLength(
            entry.raw,
            maximum: LogBackfillLimits.maximumRawLineBytes,
            field: "raw",
            index: index,
            providerID: providerID
        )

        try validateByteLength(
            entry.sourceTimestamp,
            maximum: LogBackfillLimits.maximumSourceTimestampBytes,
            field: "sourceTimestamp",
            index: index,
            providerID: providerID
        )
        try validateByteLength(
            entry.sourceLevel,
            maximum: LogBackfillLimits.maximumSourceLevelBytes,
            field: "sourceLevel",
            index: index,
            providerID: providerID
        )
        try validateByteLength(
            entry.message,
            maximum: LogBackfillLimits.maximumMessageBytes,
            field: "message",
            index: index,
            providerID: providerID
        )
        try validateByteLength(
            entry.tag,
            maximum: LogBackfillLimits.maximumTagBytes,
            field: "tag",
            index: index,
            providerID: providerID
        )
        try validateByteLength(
            entry.process,
            maximum: LogBackfillLimits.maximumProcessBytes,
            field: "process",
            index: index,
            providerID: providerID
        )
        try validateByteLength(
            entry.subsystem,
            maximum: LogBackfillLimits.maximumSubsystemBytes,
            field: "subsystem",
            index: index,
            providerID: providerID
        )
        try validateByteLength(
            entry.category,
            maximum: LogBackfillLimits.maximumCategoryBytes,
            field: "category",
            index: index,
            providerID: providerID
        )

        if let processID = entry.processID, processID < 0 {
            throw logEntryError(
                providerID: providerID,
                index: index,
                field: "processId",
                message: "Log provider returned a negative process identifier."
            )
        }
        if let threadID = entry.threadID, threadID < 0 {
            throw logEntryError(
                providerID: providerID,
                index: index,
                field: "threadId",
                message: "Log provider returned a negative thread identifier."
            )
        }
    }

    private static func validateByteLength(
        _ value: String?,
        maximum: Int,
        field: String,
        index: Int,
        providerID: String
    ) throws {
        guard let value else { return }
        let actual = value.lengthOfBytes(using: .utf8)
        guard actual <= maximum else {
            throw logEntryError(
                providerID: providerID,
                index: index,
                field: field,
                message: "Log provider returned an oversized entry field.",
                extraDetails: [
                    .init(key: "maximumBytes", value: String(maximum)),
                    .init(key: "actualBytes", value: String(actual)),
                ]
            )
        }
    }

    private static func logEntryError(
        providerID: String,
        index: Int,
        field: String,
        message: String,
        extraDetails: [TrailErrorDetail] = []
    ) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: message,
            details: [
                .init(key: "providerId", value: providerID),
                .init(key: "entryIndex", value: String(index)),
                .init(key: "field", value: field),
            ] + extraDetails
        )
    }
}
