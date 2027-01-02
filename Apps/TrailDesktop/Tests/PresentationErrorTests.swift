import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Typed error presentation")
struct PresentationErrorTests {
    @Test("Capability errors become a non-fallback UI state")
    func mapsCapabilityUnavailable() {
        let source = TrailClientError(
            code: .capabilityUnavailable,
            message: "provider absent",
            retryable: false,
            correlationID: "test-correlation"
        )

        let mapped = PresentationError.map(source)

        #expect(mapped.kind == .capability)
        #expect(mapped.localizationKey.key == "error.capability_unavailable")
        #expect(mapped.technicalCode == "capability_unavailable")
        #expect(mapped.correlationID == "test-correlation")
        #expect(!mapped.retryable)
    }

    @Test("Transient device errors preserve retryability")
    func mapsRetryableDeviceError() {
        let source = TrailClientError(
            code: .deviceChanged,
            message: "generation changed",
            retryable: true
        )

        let mapped = PresentationError.map(source)

        #expect(mapped.kind == .device)
        #expect(mapped.retryable)
    }

    @Test("A refused engine version names the version found and the ones accepted")
    func mapsRefusedEngineVersion() {
        let source = TrailClientError(
            code: .runnerIncompatible,
            message: "engine version",
            retryable: false,
            details: [
                .init(key: "reason", value: "android_engine_version"),
                .init(key: "found", value: "0.113.0"),
                .init(key: "minimum", value: "0.112.0"),
                .init(key: "before", value: "0.113.0"),
            ]
        )

        let mapped = PresentationError.map(source)

        #expect(mapped.localizationKey.key == "error.instance_engine_version_android %@ %@ %@")
        var english = mapped.localizationKey
        english.locale = Locale(identifier: "en")
        #expect(String(localized: english)
            == "apksim 0.113.0 isn’t supported. Use version 0.112.0 or later, earlier than 0.113.0.")
    }

    @Test("Cancellation remains typed")
    func mapsCancellation() {
        let mapped = PresentationError.map(CancellationError())
        #expect(mapped.kind == .cancelled)
        #expect(mapped.technicalCode == "cancelled")
    }

    @Test("Action outcome unknown maps to timeout with dedicated guidance and preserves retryability")
    func mapsActionOutcomeUnknown() {
        let retryableError = TrailClientError(
            code: .actionOutcomeUnknown,
            message: "timed out after send",
            retryable: true,
            correlationID: "corr-1"
        )
        let mappedRetryable = PresentationError.map(retryableError)
        #expect(mappedRetryable.kind == .timeout)
        #expect(mappedRetryable.localizationKey.key == "error.action_outcome_unknown")
        #expect(mappedRetryable.technicalCode == "action_outcome_unknown")
        #expect(mappedRetryable.retryable)
        #expect(mappedRetryable.correlationID == "corr-1")

        let nonRetryableError = TrailClientError(
            code: .actionOutcomeUnknown,
            message: "timed out after send",
            retryable: false
        )
        let mappedNonRetryable = PresentationError.map(nonRetryableError)
        #expect(mappedNonRetryable.kind == .timeout)
        #expect(mappedNonRetryable.localizationKey.key == "error.action_outcome_unknown")
        #expect(!mappedNonRetryable.retryable)
    }

    @Test("A daemon error keeps its report for Details: code, message, safe details, correlation id")
    func keepsDaemonReport() {
        let mapped = PresentationError.map(TrailClientError(
            code: .invalidArgument,
            message: "The application does not register the route of this URL.",
            correlationID: "01KCORRELATION",
            details: [
                .init(key: "reason", value: "route_not_registered"),
                .init(key: "selector", value: "SECRET"),
            ]
        ))

        let text = mapped.detailsText
        #expect(text.hasPrefix("""
        code: invalid_argument
        message: The application does not register the route of this URL.
        reason: route_not_registered
        correlationId: 01KCORRELATION
        """))
        #expect(text.contains("\ntrail: "))
        #expect(text.contains("\nmacOS: "))
        #expect(!text.contains("SECRET"))
    }

    @Test("An error the Desktop raised itself reports only its code")
    func localErrorReportsCode() {
        let local = PresentationError(
            kind: .device,
            localizationKey: "error.device_unavailable",
            technicalCode: "device_not_ready",
            retryable: true
        )
        #expect(local.report.text == "code: device_not_ready")
    }
}
