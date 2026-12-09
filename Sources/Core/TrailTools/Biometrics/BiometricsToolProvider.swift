import Synchronization
import TrailRuntime

public protocol BiometricsToolProvider: ToolProvider {
    func detectBiometricPrompt(
        for context: ToolSessionContext
    ) async throws -> BiometricPromptProviderPayload

    func biometricEnrollment(for context: ToolSessionContext) async throws -> Bool

    /// The device's biometric sensor, or nil when the provider cannot tell.
    func biometricSensor(for context: ToolSessionContext) async -> BiometricModality?

    func setBiometricEnrollment(
        _ enrolled: Bool,
        for context: ToolSessionContext
    ) async throws -> Bool

    func respondToBiometricPrompt(
        _ outcome: BiometricMatchOutcome,
        for context: ToolSessionContext
    ) async throws

    /// True when setting the enrollment walks the device's own screens through Session input
    /// (each tap is ordered on its own, and an observation inside one ordered mutation reads as
    /// stale). False keeps the whole change one ordered Session mutation.
    var setsEnrollmentThroughSessionInput: Bool { get }
}

public extension BiometricsToolProvider {
    func biometricSensor(for context: ToolSessionContext) async -> BiometricModality? { nil }

    var setsEnrollmentThroughSessionInput: Bool { false }
}

public extension TrailToolbox {
    func detectBiometricPrompt(
        using access: DeviceSessionAccess
    ) async throws -> BiometricPromptResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let payload = try await biometricsProvider(for: context).detectBiometricPrompt(for: context)
        guard payload.active == (payload.modality != .none),
              payload.active || payload.anchor == nil
        else {
            throw TrailError(
                code: .internal,
                message: "Biometrics provider returned an incoherent prompt state."
            )
        }
        return BiometricPromptResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            active: payload.active,
            modality: payload.modality,
            anchor: payload.anchor,
            purpose: payload.purpose
        )
    }

    func biometricEnrollment(
        using access: DeviceSessionAccess
    ) async throws -> BiometricEnrollmentResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try biometricsProvider(for: context)
        let enrolled = try await provider.biometricEnrollment(for: context)
        return enrollmentResult(enrolled, sensor: await provider.biometricSensor(for: context), context: context)
    }

    func setBiometricEnrollment(
        _ enrolled: Bool,
        using access: DeviceSessionAccess
    ) async throws -> BiometricEnrollmentResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try biometricsProvider(for: context)
        let confirmed = Mutex<Bool?>(nil)
        if provider.setsEnrollmentThroughSessionInput {
            let value = try await provider.setBiometricEnrollment(enrolled, for: context)
            confirmed.withLock { $0 = value }
        } else {
            _ = try await access.performOrderedMutation(label: "tools.biometrics.set-enrollment") {
                let value = try await provider.setBiometricEnrollment(enrolled, for: context)
                confirmed.withLock { $0 = value }
            }
        }
        guard confirmed.withLock({ $0 }) == enrolled else {
            throw TrailError(
                code: .actionOutcomeUnknown,
                message: "The requested biometric enrollment state could not be confirmed."
            )
        }
        return enrollmentResult(enrolled, sensor: await provider.biometricSensor(for: context), context: context)
    }

    func respondToBiometricPrompt(
        _ outcome: BiometricMatchOutcome,
        using access: DeviceSessionAccess
    ) async throws -> BiometricMatchResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try biometricsProvider(for: context)
        _ = try await access.performOrderedMutation(label: "tools.biometrics.\(outcome.rawValue)") {
            try await provider.respondToBiometricPrompt(outcome, for: context)
        }
        return BiometricMatchResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            outcome: outcome
        )
    }

    private func biometricsProvider(
        for context: ToolSessionContext
    ) throws -> any BiometricsToolProvider {
        let provider = try provider(for: context)
        guard let biometricsProvider = provider as? any BiometricsToolProvider else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not implement biometrics.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "capability", value: ToolCapabilityID.biometrics.rawValue),
                ]
            )
        }
        return biometricsProvider
    }

    private func enrollmentResult(
        _ enrolled: Bool,
        sensor: BiometricModality?,
        context: ToolSessionContext
    ) -> BiometricEnrollmentResult {
        BiometricEnrollmentResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            enrolled: enrolled,
            sensor: sensor
        )
    }
}
