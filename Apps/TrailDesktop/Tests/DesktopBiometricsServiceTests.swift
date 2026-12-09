import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop Biometrics service adapter")
struct DesktopBiometricsServiceTests {
    @Test("Capability mapping preserves independent operation availability")
    func operationAvailabilityIsIndependent() {
        let report = ToolCapabilityReport(
            providerID: "fixture",
            deviceID: "ios:one",
            sessionID: "session-1",
            generation: 4,
            capabilities: [
                ToolCapabilityAvailability(
                    capabilityID: .biometrics,
                    status: .degraded,
                    operations: [
                        operation("detect-prompt", .ready),
                        operation("get-enrollment", .degraded),
                        operation("set-enrollment", .unavailable, code: "set_denied"),
                        operation("match", .ready),
                        operation("non-match", .unavailable, code: "non_match_denied"),
                    ],
                    diagnostic: diagnostic("biometrics_degraded")
                ),
            ],
            metadata: metadata()
        )

        let capability = TrailDesktopService.biometricsCapability(
            report,
            expectedDeviceID: "ios:one"
        )

        #expect(capability.detectPrompt.status == .ready)
        #expect(capability.getEnrollment.status == .degraded)
        #expect(capability.setEnrollment.status == .unavailable)
        #expect(capability.setEnrollment.diagnostic?.code == "set_denied")
        #expect(capability.match.status == .ready)
        #expect(capability.nonMatch.status == .unavailable)
        #expect(capability.nonMatch.diagnostic?.code == "non_match_denied")
        #expect(capability.hasUsableOperation)
    }

    @Test("Android typed unavailable capability is preserved without platform inference")
    func typedUnavailableCapability() {
        let androidDiagnostic = diagnostic("android_biometrics_unavailable")
        let unavailableOperations = [
            "detect-prompt", "get-enrollment", "set-enrollment", "match", "non-match",
        ].map {
            operation($0, .unavailable, diagnostic: androidDiagnostic)
        }
        let report = ToolCapabilityReport(
            providerID: "android-emulator-tools",
            deviceID: "android:pixel",
            sessionID: "session-1",
            generation: 1,
            capabilities: [
                ToolCapabilityAvailability(
                    capabilityID: .biometrics,
                    status: .unavailable,
                    operations: unavailableOperations,
                    diagnostic: androidDiagnostic
                ),
            ],
            metadata: metadata()
        )

        let capability = TrailDesktopService.biometricsCapability(
            report,
            expectedDeviceID: "android:pixel"
        )

        #expect(!capability.hasUsableOperation)
        #expect(capability.detectPrompt.diagnostic?.code == "android_biometrics_unavailable")
        #expect(capability.getEnrollment.status == .unavailable)
        #expect(capability.setEnrollment.status == .unavailable)
        #expect(capability.match.status == .unavailable)
        #expect(capability.nonMatch.status == .unavailable)
    }

    @Test("Missing operations do not inherit capability-level readiness")
    func missingOperationIsUnavailable() {
        let report = ToolCapabilityReport(
            providerID: "fixture",
            deviceID: "ios:one",
            sessionID: "session-1",
            generation: 1,
            capabilities: [
                ToolCapabilityAvailability(
                    capabilityID: .biometrics,
                    status: .ready,
                    operations: [operation("match", .ready)]
                ),
            ],
            metadata: metadata()
        )

        let capability = TrailDesktopService.biometricsCapability(
            report,
            expectedDeviceID: "ios:one"
        )

        #expect(capability.match.status == .ready)
        #expect(capability.detectPrompt.status == .unavailable)
        #expect(capability.detectPrompt.diagnostic?.code == "biometrics_detect-prompt_missing")
        #expect(capability.getEnrollment.status == .unavailable)
    }

    @Test("Prompt mapping validates identity and coherence")
    func promptMappingValidation() throws {
        let prompt = BiometricPromptResult(
            deviceID: "ios:one",
            sessionID: "session-1",
            generation: 7,
            active: true,
            modality: .face,
            anchor: NormalizedRect(x: 0.2, y: 0.3, width: 0.4, height: 0.2),
            metadata: metadata()
        )

        let mapped = try TrailDesktopService.biometricPrompt(
            prompt,
            expectedDeviceID: "ios:one"
        )

        #expect(mapped.target.deviceID == "ios:one")
        #expect(mapped.generation == 7)
        #expect(mapped.active)
        #expect(mapped.modality == .face)
        #expect(mapped.anchor == DesktopBiometricAnchor(x: 0.2, y: 0.3, width: 0.4, height: 0.2))

        #expect(throws: DesktopBiometricsServiceError.self) {
            try TrailDesktopService.biometricPrompt(prompt, expectedDeviceID: "ios:two")
        }

        let incoherent = BiometricPromptResult(
            deviceID: "ios:one",
            sessionID: "session-1",
            generation: 7,
            active: false,
            modality: .face,
            anchor: nil,
            metadata: metadata()
        )
        #expect(throws: DesktopBiometricsServiceError.self) {
            try TrailDesktopService.biometricPrompt(incoherent, expectedDeviceID: "ios:one")
        }
    }

    @Test("Enrollment and response mapping retain confirmed provenance")
    func mutationMapping() throws {
        let enrollment = try TrailDesktopService.biometricEnrollment(
            BiometricEnrollmentResult(
                deviceID: "ios:one",
                sessionID: "session-2",
                generation: 9,
                enrolled: true,
                metadata: metadata(correlationID: "enrollment")
            ),
            expectedDeviceID: "ios:one"
        )
        let response = try TrailDesktopService.biometricMatch(
            BiometricMatchResult(
                deviceID: "ios:one",
                sessionID: "session-2",
                generation: 9,
                outcome: .nonMatch,
                metadata: metadata(correlationID: "response")
            ),
            expectedDeviceID: "ios:one"
        )

        #expect(enrollment.enrolled)
        #expect(enrollment.correlationID == "enrollment")
        #expect(response.outcome == .nonMatch)
        #expect(response.correlationID == "response")
    }
}

private func operation(
    _ id: String,
    _ status: ToolCapabilityStatus,
    code: String? = nil,
    diagnostic explicitDiagnostic: SafeDiagnostic? = nil
) -> ToolOperationAvailability {
    ToolOperationAvailability(
        operationID: id,
        status: status,
        diagnostic: explicitDiagnostic ?? code.map(diagnostic)
    )
}

private func diagnostic(_ code: String) -> SafeDiagnostic {
    SafeDiagnostic(code: code, message: code)
}

private func metadata(correlationID: String = "correlation") -> ResponseMetadata {
    ResponseMetadata(protocolVersion: .current, correlationID: correlationID)
}
