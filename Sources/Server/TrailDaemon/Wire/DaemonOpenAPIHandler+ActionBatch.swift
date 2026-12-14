import Foundation
import OpenAPIRuntime
import TrailAPITypes
import TrailRuntime

extension DaemonOpenAPIHandler {
    func runActionBatch(
        _ input: Operations.RunActionBatch.Input,
    ) async throws -> Operations.RunActionBatch.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ActionBatchRequest = switch input.body {
            case let .json(request): request
            }
            let batchID = try Self.batchID(request.batchId)
            let deviceID = try await application.resolveDeviceSelector(request.deviceId)
            let reader = AgentScreenReferences.Reader(
                deviceID: deviceID,
                kind: try DaemonWireMapper.sessionClientKind(request.clientKind),
                instanceID: request.clientInstanceId
            )
            // Every `@eN` resolves now, against what this reader was shown, before any step runs.
            let validated = try AgentScreenReferences.$reader.withValue(reader) {
                try DaemonActionBatchWire.validate(request)
            }
            let result = try await application.runActionBatch(
                batchID: batchID,
                deviceID: deviceID,
                owner: SessionOwnerRequest(
                    clientKind: reader.kind,
                    clientInstanceID: reader.instanceID,
                    operation: "batch",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
                validated: validated
            )
            let projection = request.perceptionProjection ?? .canonical
            if projection == .agent, let screen = result.synchronization?.terminalSnapshot {
                AgentScreenReferences.shared.record(AgentPerceptionProjector().project(screen), for: reader)
            }
            let body = Components.Schemas.ActionBatchResponse(
                result: try DaemonActionBatchWire.result(
                    result,
                    batchID: batchID,
                    deviceID: deviceID,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                    projection: projection
                ),
                metadata: DaemonWireMapper.metadata(correlationID: context.correlationID, protocolVersion: context.protocolVersion)
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(try DaemonActionBatchWire.masked(body, validated.mask))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func readActionBatch(
        _ input: Operations.ReadActionBatch.Input,
    ) async throws -> Operations.ReadActionBatch.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ActionBatchQueryRequest = switch input.body {
            case let .json(request): request
            }
            let entry = try await application.readActionBatch(batchID: request.batchId)
            let body = Components.Schemas.ActionBatchDetailResponse(
                detail: try DaemonActionBatchWire.detail(
                    entry.result,
                    batchID: request.batchId,
                    deviceID: entry.deviceID,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ),
                metadata: DaemonWireMapper.metadata(correlationID: context.correlationID, protocolVersion: context.protocolVersion)
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(try DaemonActionBatchWire.masked(body, entry.mask))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func cancelActionBatch(
        _ input: Operations.CancelActionBatch.Input,
    ) async throws -> Operations.CancelActionBatch.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ActionBatchQueryRequest = switch input.body {
            case let .json(request): request
            }
            let entry = try await application.cancelActionBatch(batchID: request.batchId)
            let body = Components.Schemas.ActionBatchResponse(
                result: try DaemonActionBatchWire.result(
                    entry.result,
                    batchID: request.batchId,
                    deviceID: entry.deviceID,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                    projection: .canonical
                ),
                metadata: DaemonWireMapper.metadata(correlationID: context.correlationID, protocolVersion: context.protocolVersion)
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(try DaemonActionBatchWire.masked(body, entry.mask))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func assertElement(
        _ input: Operations.AssertElement.Input,
    ) async throws -> Operations.AssertElement.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ElementAssertionRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(request.deviceId)
            let reader = AgentScreenReferences.Reader(
                deviceID: deviceID,
                kind: try DaemonWireMapper.sessionClientKind(request.clientKind),
                instanceID: request.clientInstanceId
            )
            let wait = try AgentScreenReferences.$reader.withValue(reader) {
                try DaemonActionBatchWire.assertionRequest(
                    element: request.element,
                    applicationID: request.applicationId,
                    timeoutMilliseconds: request.timeoutMilliseconds,
                    pollIntervalMilliseconds: request.pollIntervalMilliseconds,
                    request: (request.deviceId, request.clientKind, request.clientInstanceId)
                )
            }
            let result = try await application.waitForSynchronization(
                deviceID: deviceID,
                owner: SessionOwnerRequest(
                    clientKind: reader.kind,
                    clientInstanceID: reader.instanceID,
                    operation: "assertion.element",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
                request: wait
            )
            // A screen that could not be read is the environment's failure, never the app's.
            if result.terminal == .failed {
                throw TrailError(
                    code: result.failureCode ?? .internal,
                    message: "The assertion could not read the screen (\((result.failureCode ?? .internal).rawValue)).",
                    retryable: true
                )
            }
            let projection = request.perceptionProjection ?? .canonical
            if projection == .agent, let screen = result.terminalSnapshot {
                AgentScreenReferences.shared.record(AgentPerceptionProjector().project(screen), for: reader)
            }
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    passed: result.terminal == .satisfied,
                    result: try DaemonWireMapper.synchronizationWaitResponse(
                        result,
                        correlationID: context.correlationID,
                        protocolVersion: context.protocolVersion,
                        perceptionProjection: projection
                    ).result,
                    metadata: DaemonWireMapper.metadata(correlationID: context.correlationID, protocolVersion: context.protocolVersion)
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    /// Batch ids are canonical lowercase UUIDs chosen by the client.
    static func batchID(_ text: String) throws -> String {
        guard UUID(uuidString: text)?.uuidString.lowercased() == text else {
            throw TrailError(
                code: .invalidArgument,
                message: "A batch id is a lowercase UUID.",
                details: [.init(key: "field", value: "batchId")]
            )
        }
        return text
    }
}
