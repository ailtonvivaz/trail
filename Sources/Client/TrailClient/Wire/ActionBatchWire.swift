import Foundation
import TrailAPITypes
import TrailToolCalls

/// Wires without action batches (test fakes) answer that they lack them.
extension TrailClientWire {
    func runActionBatch(
        deviceID _: String,
        batchID _: String,
        steps _: [TrailActionBatchStep],
        secrets _: [String: String],
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
        agentEvidence _: Bool
    ) async throws -> TrailActionBatchResult { throw actionBatchUnavailable() }
    func readActionBatch(batchID _: String) async throws -> TrailActionBatchDetail { throw actionBatchUnavailable() }
    func cancelActionBatch(batchID _: String) async throws -> TrailActionBatchResult { throw actionBatchUnavailable() }
    func assertElement(
        deviceID _: String,
        applicationID _: String?,
        condition _: ElementWaitCondition,
        timeoutMilliseconds _: UInt64,
        pollIntervalMilliseconds _: UInt64?,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
        agentEvidence _: Bool
    ) async throws -> TrailElementAssertion { throw actionBatchUnavailable() }

    private func actionBatchUnavailable() -> TrailClientError {
        TrailClientError(code: .capabilityUnavailable, message: "Action batches are unavailable.")
    }
}

extension OpenAPIWireClient {
    func runActionBatch(
        deviceID: String,
        batchID: String,
        steps: [TrailActionBatchStep],
        secrets: [String: String],
        clientKind: TrailClientKind,
        clientInstanceID: String,
        agentEvidence: Bool
    ) async throws -> TrailActionBatchResult {
        let projection: Components.Schemas.PerceptionProjection? = agentEvidence ? .agent : nil
        do {
            let wireSteps = try steps.map(ActionBatchWireMapper.wireStep)
            // A batch answers when its last step ends, up to the daemon's 240 s budget: past the
            // ordinary 60 s (15 s over Remote) request timeout, so it goes on the long session.
            switch try await deviceLifecycleAPI.runActionBatch(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown,
                    clientInstanceId: clientInstanceID,
                    batchId: batchID,
                    steps: wireSteps,
                    secrets: secrets.isEmpty ? nil : .init(additionalProperties: secrets),
                    perceptionProjection: projection
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                let result = try ActionBatchWireMapper.result(body.result)
                try validatePerceptionProjection(result.synchronization?.terminalSnapshot, requested: projection)
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func readActionBatch(batchID: String) async throws -> TrailActionBatchDetail {
        do {
            switch try await api.readActionBatch(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(batchId: batchID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return try ActionBatchWireMapper.detail(body.detail)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func cancelActionBatch(batchID: String) async throws -> TrailActionBatchResult {
        do {
            switch try await api.cancelActionBatch(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(batchId: batchID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return try ActionBatchWireMapper.result(body.result)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func assertElement(
        deviceID: String,
        applicationID: String?,
        condition: ElementWaitCondition,
        timeoutMilliseconds: UInt64,
        pollIntervalMilliseconds: UInt64?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        agentEvidence: Bool
    ) async throws -> TrailElementAssertion {
        let projection: Components.Schemas.PerceptionProjection? = agentEvidence ? .agent : nil
        do {
            switch try await api.assertElement(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown,
                    clientInstanceId: clientInstanceID,
                    applicationId: applicationID,
                    element: GeneratedModelMapper.wireElementWaitCondition(condition),
                    timeoutMilliseconds: Int(clamping: timeoutMilliseconds),
                    pollIntervalMilliseconds: pollIntervalMilliseconds.map { Int(clamping: $0) },
                    perceptionProjection: projection
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                let synchronization = try GeneratedModelMapper.synchronizationResult(body.result)
                try validatePerceptionProjection(synchronization.terminalSnapshot, requested: projection)
                return TrailElementAssertion(passed: body.passed, synchronization: synchronization)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }
}

/// Generated batch types to the client's models.
enum ActionBatchWireMapper {
    static func wireStep(_ step: TrailActionBatchStep) throws -> Components.Schemas.ActionBatchStep {
        try JSONDecoder().decode(Components.Schemas.ActionBatchStep.self, from: JSONEncoder().encode(step))
    }

    static func result(_ source: Components.Schemas.ActionBatchResult) throws -> TrailActionBatchResult {
        guard let verdict = TrailActionBatchVerdict(rawValue: source.verdict.rawValue) else {
            throw invalid("verdict")
        }
        return try TrailActionBatchResult(
            batchID: source.batchId,
            deviceID: source.deviceId,
            verdict: verdict,
            startedAt: source.startedAt,
            finishedAt: source.finishedAt,
            stoppedAt: source.stoppedAt,
            steps: source.steps.map(step),
            synchronization: source.synchronization.map { result in
                let tap = source.steps.last(where: { $0.verdict != .skipped })?.tool == "tap"
                return try GeneratedModelMapper.synchronizationResult(
                    result, afterTapOn: tap ? result.baseline?.applicationId : nil
                )
            }
        )
    }

    static func step(_ source: Components.Schemas.ActionBatchStepResult) throws -> TrailActionBatchStepResult {
        guard let verdict = TrailActionBatchStepVerdict(rawValue: source.verdict.rawValue) else {
            throw invalid("steps.verdict")
        }
        return TrailActionBatchStepResult(
            index: source.index,
            title: source.title,
            tool: source.tool,
            summary: source.summary,
            verdict: verdict,
            code: source.code,
            message: source.message,
            durationMilliseconds: source.durationMilliseconds,
            effectUncertain: source.effectUncertain,
            note: source.note
        )
    }

    static func detail(_ source: Components.Schemas.ActionBatchDetail) throws -> TrailActionBatchDetail {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try TrailActionBatchDetail(
            result: result(source.result),
            steps: source.steps.map {
                try JSONDecoder().decode(ToolCallValue.self, from: encoder.encode($0))
            }
        )
    }

    private static func invalid(_ field: String) -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon returned an invalid action batch.",
            details: [.init(key: "field", value: field)]
        )
    }
}
