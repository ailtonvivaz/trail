import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Daemon stable error-code matrix")
struct DaemonErrorCodeMatrixTests {
    @Test(
        "required Runtime errors preserve their public code and HTTP class",
        arguments: daemonErrorCases
    )
    fileprivate func requiredErrorsRemainDistinct(testCase: DaemonErrorCase) {
        let mapped = DaemonWireMapper.wireError(
            TrailError(
                code: testCase.code,
                message: "Safe matrix message.",
                retryable: testCase.retryable,
                details: [.init(key: "deviceId", value: "ios-simulator:matrix")],
                causes: [testCase.code]
            ),
            correlationID: "corr-error-matrix"
        )

        #expect(mapped.statusCode == testCase.expectedHTTPStatus)
        #expect(mapped.envelope.error.code.rawValue == testCase.expectedRawCode)
        #expect(mapped.envelope.error.retryable == testCase.retryable)
        #expect(mapped.envelope.error.correlationId == "corr-error-matrix")
        #expect(mapped.envelope.error.causes.map(\.rawValue) == [testCase.expectedRawCode])
    }

    @Test("Error codes are unique and remain exactly spelled")
    func requiredCodeVocabularyIsStable() {
        let rawCodes = daemonErrorCases.map(\.expectedRawCode)
        #expect(Set(rawCodes).count == daemonErrorCases.count)
        #expect(Set(rawCodes) == Set([
            "device_not_found",
            "device_not_ready",
            "application_not_running",
            "target_not_found",
            "target_ambiguous",
            "target_not_actionable",
            "input_unsupported",
            "action_outcome_unknown",
            "fill_verification_failed",
            "runner_incompatible",
            "claim_conflict",
            "device_control_conflict",
            "cancelled",
            "timeout",
            "session_stale",
            "observation_stale",
        ]))
    }
}

private struct DaemonErrorCase: Sendable, CustomTestStringConvertible {
    let code: TrailErrorCode
    let expectedRawCode: String
    let expectedHTTPStatus: Int
    let retryable: Bool

    var testDescription: String { expectedRawCode }
}

private let daemonErrorCases: [DaemonErrorCase] = [
    .init(
        code: .deviceNotFound,
        expectedRawCode: "device_not_found",
        expectedHTTPStatus: 404,
        retryable: false
    ),
    .init(
        code: .deviceNotReady,
        expectedRawCode: "device_not_ready",
        expectedHTTPStatus: 503,
        retryable: true
    ),
    .init(
        code: .applicationNotRunning,
        expectedRawCode: "application_not_running",
        expectedHTTPStatus: 409,
        retryable: true
    ),
    .init(
        code: .targetNotFound,
        expectedRawCode: "target_not_found",
        expectedHTTPStatus: 404,
        retryable: false
    ),
    .init(
        code: .targetAmbiguous,
        expectedRawCode: "target_ambiguous",
        expectedHTTPStatus: 409,
        retryable: false
    ),
    .init(
        code: .targetNotActionable,
        expectedRawCode: "target_not_actionable",
        expectedHTTPStatus: 409,
        retryable: false
    ),
    .init(
        code: .inputUnsupported,
        expectedRawCode: "input_unsupported",
        expectedHTTPStatus: 422,
        retryable: false
    ),
    .init(
        code: .fillVerificationFailed,
        expectedRawCode: "fill_verification_failed",
        expectedHTTPStatus: 409,
        retryable: false
    ),
    .init(
        code: .actionOutcomeUnknown,
        expectedRawCode: "action_outcome_unknown",
        expectedHTTPStatus: 502,
        retryable: false
    ),
    .init(
        code: .runnerIncompatible,
        expectedRawCode: "runner_incompatible",
        expectedHTTPStatus: 503,
        retryable: false
    ),
    .init(
        code: .claimConflict,
        expectedRawCode: "claim_conflict",
        expectedHTTPStatus: 409,
        retryable: false
    ),
    .init(
        code: .deviceControlConflict,
        expectedRawCode: "device_control_conflict",
        expectedHTTPStatus: 409,
        retryable: true
    ),
    .init(
        code: .cancelled,
        expectedRawCode: "cancelled",
        expectedHTTPStatus: 409,
        retryable: false
    ),
    .init(
        code: .timeout,
        expectedRawCode: "timeout",
        expectedHTTPStatus: 504,
        retryable: true
    ),
    .init(
        code: .sessionStale,
        expectedRawCode: "session_stale",
        expectedHTTPStatus: 409,
        retryable: false
    ),
    .init(
        code: .observationStale,
        expectedRawCode: "observation_stale",
        expectedHTTPStatus: 409,
        retryable: true
    ),
]
