import Foundation
import TrailLogging

// Action batches and element assertions: the daemon checks every step, runs it through that
// step's own call and answers a line per step. CLI and MCP both come through here.

extension TrailClient {
    /// Runs `steps` on the device in one call and answers when the last one ends. Cancelling the
    /// calling task cancels the batch on the daemon before the next step.
    ///
    /// `secrets` fill `${NAME}` in the steps; their values never come back in the answer.
    public func runActionBatch(
        deviceID: String,
        steps: [TrailActionBatchStep],
        secrets: [String: String] = [:],
        batchID: String = UUID().uuidString.lowercased(),
        agentEvidence: Bool = false
    ) async throws -> TrailActionBatchResult {
        try validateOperationIdentity(deviceID: deviceID)
        // A batch has effects: never replay it on a refreshed endpoint.
        let host = try requireHostServices()
        let state = try await ensureDaemonState()
        let wire = host.wireFactory.makeClient(for: state.endpoint.naming(clientName))
        let client = self
        return try await withTaskCancellationHandler {
            try await wire.runActionBatch(
                deviceID: deviceID,
                batchID: batchID,
                steps: steps,
                secrets: secrets,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
                agentEvidence: agentEvidence
            )
        } onCancel: {
            Task { await client.cancelAbandonedBatch(batchID) }
        }
    }

    /// A recent batch by id with the full answer of each step that ran.
    public func readActionBatch(batchID: String) async throws -> TrailActionBatchDetail {
        try await withEnsuredHostWire { try await $0.readActionBatch(batchID: batchID) }
    }

    /// Cancels a running batch before its next step and answers its result.
    public func cancelActionBatch(batchID: String) async throws -> TrailActionBatchResult {
        try await withEnsuredHostWire { try await $0.cancelActionBatch(batchID: batchID) }
    }

    /// Whether `condition` holds on screen within the timeout. `passed: false` is the app's answer;
    /// a screen that could not be read is an error.
    public func assertElement(
        deviceID: String,
        applicationID: String?,
        condition: ElementWaitCondition,
        timeoutMilliseconds: UInt64 = SynchronizationLimits.defaultTimeoutMilliseconds,
        pollIntervalMilliseconds: UInt64? = nil,
        agentEvidence: Bool = false
    ) async throws -> TrailElementAssertion {
        try validateOperationIdentity(deviceID: deviceID)
        if let applicationID { try validateApplicationIdentity(applicationID) }
        return try await withEnsuredHostWire {
            try await $0.assertElement(
                deviceID: deviceID,
                applicationID: applicationID,
                condition: condition,
                timeoutMilliseconds: timeoutMilliseconds,
                pollIntervalMilliseconds: pollIntervalMilliseconds,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
                agentEvidence: agentEvidence
            )
        }
    }

    private func cancelAbandonedBatch(_ batchID: String) async {
        do {
            _ = try await cancelActionBatch(batchID: batchID)
        } catch {
            // The batch may not have reached the daemon yet, or already ended.
            TrailLogger(.client, "action-batch").debug("Cancelling an abandoned batch failed", [
                "batch": .id(batchID),
                "error": .private(String(describing: error)),
            ])
        }
    }
}
