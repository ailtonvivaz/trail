import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient stable error-code matrix")
struct TrailClientErrorCodeMatrixTests {
    @Test(
        "required daemon error codes cross the generated wire boundary unchanged",
        arguments: requiredClientErrorCodes
    )
    func generatedErrorMappingPreservesCode(expectedCode: TrailClientErrorCode) throws {
        let wireCode = try #require(
            Components.Schemas.ErrorCode(rawValue: expectedCode.rawValue)
        )
        let mapped = GeneratedModelMapper.clientError(.init(
            code: wireCode,
            message: "Safe matrix message.",
            retryable: true,
            correlationId: "corr-client-error-matrix",
            details: [.init(key: "deviceId", value: "ios-simulator:matrix")],
            causes: [wireCode]
        ))

        #expect(mapped.code == expectedCode)
        #expect(mapped.code.rawValue == expectedCode.rawValue)
        #expect(mapped.correlationID == "corr-client-error-matrix")
        #expect(mapped.details == [
            .init(key: "deviceId", value: "ios-simulator:matrix")
        ])
        #expect(mapped.causes == [expectedCode])
    }
}

private let requiredClientErrorCodes: [TrailClientErrorCode] = [
    .deviceNotFound,
    .deviceNotReady,
    .applicationNotRunning,
    .applicationNotInstalled,
    .targetNotFound,
    .targetAmbiguous,
    .targetNotActionable,
    .inputUnsupported,
    .actionOutcomeUnknown,
    .fillVerificationFailed,
    .runnerIncompatible,
    .claimConflict,
    .deviceControlConflict,
    .cancelled,
    .timeout,
    .sessionStale,
    .observationStale,
]
