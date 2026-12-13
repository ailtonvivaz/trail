import Foundation
import OpenAPIRuntime
import TrailAPITypes
import TrailRuntime

extension DaemonOpenAPIHandler {
    func runActionBatch(
        _ input: Operations.RunActionBatch.Input,
    ) async throws -> Operations.RunActionBatch.Output {
        let failure = errorResponse(Self.notYetServed, context: requestContext(for: input.headers.xTrailProtocolVersion))
        return .default(statusCode: failure.statusCode, failure.response)
    }

    func readActionBatch(
        _ input: Operations.ReadActionBatch.Input,
    ) async throws -> Operations.ReadActionBatch.Output {
        let failure = errorResponse(Self.notYetServed, context: requestContext(for: input.headers.xTrailProtocolVersion))
        return .default(statusCode: failure.statusCode, failure.response)
    }

    func cancelActionBatch(
        _ input: Operations.CancelActionBatch.Input,
    ) async throws -> Operations.CancelActionBatch.Output {
        let failure = errorResponse(Self.notYetServed, context: requestContext(for: input.headers.xTrailProtocolVersion))
        return .default(statusCode: failure.statusCode, failure.response)
    }

    func assertElement(
        _ input: Operations.AssertElement.Input,
    ) async throws -> Operations.AssertElement.Output {
        let failure = errorResponse(Self.notYetServed, context: requestContext(for: input.headers.xTrailProtocolVersion))
        return .default(statusCode: failure.statusCode, failure.response)
    }

    private static var notYetServed: TrailError {
        TrailError(code: .capabilityUnavailable, message: "Not served yet.")
    }
}
