import Foundation
import TrailAndroidEmulator
import TrailAndroidShared
import TrailAndroidToolsShared
import TrailRuntime
import TrailTools

extension AndroidEmulatorToolsProvider {
    var environmentCapabilities: [ToolCapabilityAvailability] {
        let hostUnavailable = tools == nil
        let hostDiagnostic = hostUnavailable ? environmentHostUnavailableDiagnostic : nil
        let locationClearDiagnostic = SafeDiagnostic(
            code: "android_location_clear_unavailable",
            message: "Android Emulator does not expose a supported primitive for clearing a simulated location.",
            fields: [
                .init(key: "providerId", value: providerID),
                .init(key: "capability", value: ToolCapabilityID.location.rawValue),
                .init(key: "operation", value: "clear"),
            ],
        )
        let biometricsDiagnostic = SafeDiagnostic(
            code: "android_biometric_enrollment_drives_settings",
            message: "Enrolling drives the emulator's Settings screens (screen lock PIN \(Self.enrollmentPIN)); "
                + "removing clears the screen lock and sets the same PIN back.",
            fields: [
                .init(key: "providerId", value: providerID),
                .init(key: "capability", value: ToolCapabilityID.biometrics.rawValue),
            ],
        )

        return [
            ToolCapabilityAvailability(
                id: .location,
                status: hostUnavailable ? .unavailable : .degraded,
                operations: [
                    ToolOperationAvailability(
                        id: "clear",
                        status: .unavailable,
                        diagnostic: hostUnavailable ? hostDiagnostic : locationClearDiagnostic,
                    ),
                    ToolOperationAvailability(
                        id: "current",
                        status: hostUnavailable ? .unavailable : .ready,
                        diagnostic: hostDiagnostic,
                    ),
                    ToolOperationAvailability(
                        id: "set",
                        status: hostUnavailable ? .unavailable : .ready,
                        diagnostic: hostDiagnostic,
                    ),
                ],
                diagnostic: hostUnavailable ? hostDiagnostic : locationClearDiagnostic,
            ),
            permissionsCapability,
            ToolCapabilityAvailability(
                id: .biometrics,
                status: hostUnavailable ? .unavailable : .degraded,
                operations: ["detect-prompt", "get-enrollment", "match", "non-match"].map {
                    ToolOperationAvailability(
                        id: $0,
                        status: hostUnavailable ? .unavailable : .ready,
                        diagnostic: hostDiagnostic,
                    )
                } + [
                    ToolOperationAvailability(
                        id: "set-enrollment",
                        status: hostUnavailable ? .unavailable : .degraded,
                        diagnostic: hostUnavailable ? hostDiagnostic : biometricsDiagnostic,
                    ),
                ],
                diagnostic: hostUnavailable ? hostDiagnostic : biometricsDiagnostic,
            ),
        ]
    }
}
