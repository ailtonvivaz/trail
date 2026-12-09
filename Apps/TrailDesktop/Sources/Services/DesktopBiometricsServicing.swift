import Foundation
import TrailClient

protocol DesktopBiometricsServicing: Sendable {
    func biometricsCapability(deviceID: String) async throws -> DesktopBiometricsCapability
    func detectBiometricPrompt(deviceID: String) async throws -> DesktopBiometricPromptSnapshot
    /// The same read pushed by the daemon (`biometricPrompt` topic): the current reading, then
    /// every change. The client below reconnects and resubscribes on its own; the stream never needs
    /// reopening, and a failed reading is a value, not the end.
    func observeBiometricPrompt(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopBiometricPromptReading>, any Error>
    func biometricEnrollment(deviceID: String) async throws -> DesktopBiometricEnrollmentSnapshot
    /// The same read pushed by the daemon (`biometricEnrollment` topic): the current reading, then
    /// every change (Trail's own, or enrolled outside it). Never re-read on a timer.
    func observeBiometricEnrollment(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopBiometricEnrollmentReading>, any Error>
    func setBiometricEnrollment(
        deviceID: String,
        enrolled: Bool
    ) async throws -> DesktopBiometricEnrollmentSnapshot
    func respondToBiometricPrompt(
        deviceID: String,
        outcome: DesktopBiometricMatchOutcome
    ) async throws -> DesktopBiometricMatchReceipt
}

/// One biometric prompt reading the daemon pushed: the prompt, or why it could not be read this time.
typealias DesktopBiometricPromptReading = Result<DesktopBiometricPromptSnapshot, any Error>
/// One biometric enrollment reading the daemon pushed, or why it could not be read this time.
typealias DesktopBiometricEnrollmentReading = Result<DesktopBiometricEnrollmentSnapshot, any Error>

extension DesktopBiometricsServicing {
    /// Finite compatibility bootstrap for services without the observation channel: one reading,
    /// then the end. Never add a timer here: the observation is the only reader.
    func observeBiometricEnrollment(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopBiometricEnrollmentReading>, any Error> {
        let service = self
        return AsyncThrowingStream { continuation in
            let read = Task {
                let reading: DesktopBiometricEnrollmentReading
                do {
                    reading = .success(try await service.biometricEnrollment(deviceID: deviceID))
                } catch {
                    DesktopLog.tools.debug(
                        "Finite biometric enrollment read failed for device \(deviceID, privacy: .hash): \(error: error)"
                    )
                    reading = .failure(error)
                }
                continuation.yield(.value(reading))
                continuation.finish()
            }
            continuation.onTermination = { _ in read.cancel() }
        }
    }

    /// Finite compatibility bootstrap for services without the observation channel: one reading,
    /// then the end. Never add a timer here: the observation is the only poll.
    func observeBiometricPrompt(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopBiometricPromptReading>, any Error> {
        let service = self
        return AsyncThrowingStream { continuation in
            let read = Task {
                let reading: DesktopBiometricPromptReading
                do {
                    reading = .success(try await service.detectBiometricPrompt(deviceID: deviceID))
                } catch {
                    DesktopLog.tools.debug(
                        "Finite biometric prompt read failed for device \(deviceID, privacy: .hash): \(error: error)"
                    )
                    reading = .failure(error)
                }
                continuation.yield(.value(reading))
                continuation.finish()
            }
            continuation.onTermination = { _ in read.cancel() }
        }
    }
}

// A domain-specific conformance keeps mapping here while the workspace reuses its existing
// TrailDesktopService/TrailClient instance, without adding a platform transport to the product.
extension TrailDesktopService: DesktopBiometricsServicing {
    func biometricsCapability(deviceID: String) async throws -> DesktopBiometricsCapability {
        Self.biometricsCapability(
            try await client.toolCapabilities(deviceID: deviceID),
            expectedDeviceID: deviceID
        )
    }

    func detectBiometricPrompt(deviceID: String) async throws -> DesktopBiometricPromptSnapshot {
        let result = try await client.detectBiometricPrompt(deviceID: deviceID)
        return try Self.biometricPrompt(
            result,
            expectedDeviceID: deviceID
        )
    }

    func observeBiometricPrompt(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopBiometricPromptReading>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<BiometricPromptResult>>.biometricPrompt(
                deviceID: deviceID
            )),
            topic: "biometricPrompt"
        ) { (reading: TrailObservedReading<BiometricPromptResult>) -> DesktopBiometricPromptReading in
            switch reading {
            case let .available(result):
                Result { try Self.biometricPrompt(result, expectedDeviceID: deviceID) }
            case let .unavailable(error):
                .failure(error)
            }
        }
    }

    func observeBiometricEnrollment(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopBiometricEnrollmentReading>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<BiometricEnrollmentResult>>.biometricEnrollment(
                deviceID: deviceID
            )),
            topic: "biometricEnrollment"
        ) { (reading: TrailObservedReading<BiometricEnrollmentResult>) -> DesktopBiometricEnrollmentReading in
            switch reading {
            case let .available(result):
                Result { try Self.biometricEnrollment(result, expectedDeviceID: deviceID) }
            case let .unavailable(error):
                .failure(error)
            }
        }
    }

    func biometricEnrollment(deviceID: String) async throws -> DesktopBiometricEnrollmentSnapshot {
        let result = try await client.biometricEnrollment(deviceID: deviceID)
        return try Self.biometricEnrollment(
            result,
            expectedDeviceID: deviceID
        )
    }

    func setBiometricEnrollment(
        deviceID: String,
        enrolled: Bool
    ) async throws -> DesktopBiometricEnrollmentSnapshot {
        let result = try await client.setBiometricEnrollment(deviceID: deviceID, enrolled: enrolled)
        return try Self.biometricEnrollment(
            result,
            expectedDeviceID: deviceID
        )
    }

    func respondToBiometricPrompt(
        deviceID: String,
        outcome: DesktopBiometricMatchOutcome
    ) async throws -> DesktopBiometricMatchReceipt {
        let clientOutcome: BiometricMatchOutcome = switch outcome {
        case .match: .match
        case .nonMatch: .nonMatch
        }
        let result = try await client.respondToBiometricPrompt(
            deviceID: deviceID,
            outcome: clientOutcome
        )
        return try Self.biometricMatch(
            result,
            expectedDeviceID: deviceID
        )
    }

    static func biometricsCapability(
        _ report: ToolCapabilityReport,
        expectedDeviceID: String
    ) -> DesktopBiometricsCapability {
        guard report.deviceID == expectedDeviceID else {
            return unavailableBiometricsCapability(code: "biometrics_capability_target_mismatch")
        }
        guard let capability = report.capabilities.first(where: { $0.capabilityID == .biometrics })
        else {
            return unavailableBiometricsCapability(code: "biometrics_capability_missing")
        }
        return DesktopBiometricsCapability(
            detectPrompt: biometricsOperation("detect-prompt", in: capability),
            getEnrollment: biometricsOperation("get-enrollment", in: capability),
            setEnrollment: biometricsOperation("set-enrollment", in: capability),
            match: biometricsOperation("match", in: capability),
            nonMatch: biometricsOperation("non-match", in: capability)
        )
    }

    static func biometricPrompt(
        _ result: BiometricPromptResult,
        expectedDeviceID: String
    ) throws -> DesktopBiometricPromptSnapshot {
        guard result.deviceID == expectedDeviceID else {
            throw DesktopBiometricsServiceError.invalidResponse("biometrics_prompt_target_mismatch")
        }
        guard result.active == (result.modality != .none),
              result.active || result.anchor == nil
        else {
            throw DesktopBiometricsServiceError.invalidResponse("biometrics_prompt_incoherent")
        }
        return DesktopBiometricPromptSnapshot(
            target: DesktopBiometricsTarget(deviceID: result.deviceID),
            sessionID: result.sessionID,
            generation: result.generation,
            active: result.active,
            modality: biometricModality(result.modality),
            anchor: result.anchor.map {
                DesktopBiometricAnchor(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
            },
            correlationID: result.metadata.correlationID,
            purpose: result.purpose == .enrollment ? .enrollment : .authentication
        )
    }

    static func biometricEnrollment(
        _ result: BiometricEnrollmentResult,
        expectedDeviceID: String
    ) throws -> DesktopBiometricEnrollmentSnapshot {
        guard result.deviceID == expectedDeviceID else {
            throw DesktopBiometricsServiceError.invalidResponse("biometrics_enrollment_target_mismatch")
        }
        return DesktopBiometricEnrollmentSnapshot(
            target: DesktopBiometricsTarget(deviceID: result.deviceID),
            sessionID: result.sessionID,
            generation: result.generation,
            enrolled: result.enrolled,
            sensor: result.sensor.map(biometricModality),
            correlationID: result.metadata.correlationID
        )
    }

    static func biometricMatch(
        _ result: BiometricMatchResult,
        expectedDeviceID: String
    ) throws -> DesktopBiometricMatchReceipt {
        guard result.deviceID == expectedDeviceID else {
            throw DesktopBiometricsServiceError.invalidResponse("biometrics_response_target_mismatch")
        }
        let outcome: DesktopBiometricMatchOutcome = switch result.outcome {
        case .match: .match
        case .nonMatch: .nonMatch
        }
        return DesktopBiometricMatchReceipt(
            target: DesktopBiometricsTarget(deviceID: result.deviceID),
            sessionID: result.sessionID,
            generation: result.generation,
            outcome: outcome,
            correlationID: result.metadata.correlationID
        )
    }
}

private extension TrailDesktopService {
    static func unavailableBiometricsCapability(code: String) -> DesktopBiometricsCapability {
        let unavailable = DesktopBiometricsOperationAvailability(
            status: .unavailable,
            diagnostic: DesktopBiometricsDiagnostic(code: code)
        )
        return DesktopBiometricsCapability(
            detectPrompt: unavailable,
            getEnrollment: unavailable,
            setEnrollment: unavailable,
            match: unavailable,
            nonMatch: unavailable
        )
    }

    static func biometricsOperation(
        _ operationID: String,
        in capability: ToolCapabilityAvailability
    ) -> DesktopBiometricsOperationAvailability {
        guard let operation = capability.operations.first(where: { $0.operationID == operationID })
        else {
            return DesktopBiometricsOperationAvailability(
                status: .unavailable,
                diagnostic: DesktopBiometricsDiagnostic(
                    code: "biometrics_\(operationID)_missing"
                )
            )
        }
        let status: DesktopBiometricsOperationStatus = switch operation.status {
        case .ready: .ready
        case .degraded: .degraded
        case .unavailable: .unavailable
        }
        return DesktopBiometricsOperationAvailability(
            status: status,
            diagnostic: (operation.diagnostic ?? capability.diagnostic).map {
                DesktopBiometricsDiagnostic(code: $0.code)
            }
        )
    }

    static func biometricModality(_ modality: BiometricModality) -> DesktopBiometricModality {
        switch modality {
        case .face: .face
        case .fingerprint: .fingerprint
        case .iris: .iris
        case .unknown: .unknown
        case .none: .none
        }
    }
}
