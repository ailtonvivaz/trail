import CoreGraphics
import Foundation
import TrailLogging
import TrailIOSSimulator
import TrailRuntime
import TrailTools

extension IOSSimulatorToolsProvider: BiometricsToolProvider {
    public func detectBiometricPrompt(
        for context: ToolSessionContext
    ) async throws -> BiometricPromptProviderPayload {
        try requireBiometricsContext(context)
        let geometry = try await context.access.screenGeometry().geometry
        let viewport = geometry.viewportInScreenPoints
        let points = Self.biometricScanPoints.map {
            CGPoint(
                x: viewport.x + viewport.width * $0.x,
                y: viewport.y + viewport.height * $0.y
            )
        }
        let nodes = try await accessibilityInspector.hitTest(
            deviceUDID: context.deviceID.nativeIdentifier,
            pointsInScreenPoints: points,
            geometry: geometry
        )
        guard nodes.count == points.count else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The biometric accessibility scan changed result cardinality."
            )
        }
        guard let prompt = Self.biometricPrompt(in: nodes.compactMap { $0 }) else {
            return BiometricPromptProviderPayload(active: false, modality: .none)
        }
        return BiometricPromptProviderPayload(
            active: true,
            modality: prompt.modality,
            anchor: try prompt.anchor.frameInScreenPoints.map { try Self.normalized($0, in: viewport) }
        )
    }

    public func biometricEnrollment(for context: ToolSessionContext) async throws -> Bool {
        try requireBiometricsContext(context)
        let result = try await runBiometricsCommand(
            ["spawn", context.deviceID.nativeIdentifier, "notifyutil", "-g", Self.enrollmentKey],
            operation: "get-enrollment",
            context: context
        )
        return result.standardOutput
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .last == "1"
    }

    public func biometricSensor(for context: ToolSessionContext) async -> BiometricModality? {
        do {
            switch try IOSSimulatorBiometricHardware.resolve(udid: context.deviceID.nativeIdentifier) {
            case .faceID: return .face
            case .touchID: return .fingerprint
            case .none: return BiometricModality.none
            }
        } catch {
            IOSSimulatorBiometricsLog.native.debug(
                "Biometric sensor unknown; cause=\(error: error)"
            )
            return nil
        }
    }

    public func setBiometricEnrollment(
        _ enrolled: Bool,
        for context: ToolSessionContext
    ) async throws -> Bool {
        try requireBiometricsContext(context)
        _ = try await runBiometricsCommand(
            [
                "spawn", context.deviceID.nativeIdentifier, "notifyutil", "-s",
                Self.enrollmentKey, enrolled ? "1" : "0",
            ],
            operation: "set-enrollment",
            context: context
        )
        _ = try await runBiometricsCommand(
            ["spawn", context.deviceID.nativeIdentifier, "notifyutil", "-p", Self.enrollmentKey],
            operation: "publish-enrollment",
            context: context
        )
        return try await biometricEnrollment(for: context)
    }

    public func respondToBiometricPrompt(
        _ outcome: BiometricMatchOutcome,
        for context: ToolSessionContext
    ) async throws {
        try requireBiometricsContext(context)
        let suffix = outcome == .match ? "match" : "nomatch"
        for domain in ["pearl", "fingerTouch"] {
            _ = try await runBiometricsCommand(
                [
                    "spawn", context.deviceID.nativeIdentifier, "notifyutil", "-p",
                    "com.apple.BiometricKit_Sim.\(domain).\(suffix)",
                ],
                operation: outcome.rawValue,
                context: context
            )
        }
    }
}

extension IOSSimulatorToolsProvider {
    /// The Simulator's enrollment state, read and set through notifyd (and posted on change).
    static let enrollmentKey = "com.apple.BiometricKit.enrollmentChanged"
}

private extension IOSSimulatorToolsProvider {
    func requireBiometricsContext(_ context: ToolSessionContext) throws {
        guard context.deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator biometrics provider cannot serve this device namespace."
            )
        }
    }

    func runBiometricsCommand(
        _ simctlArguments: [String],
        operation: String,
        context: ToolSessionContext
    ) async throws -> SimulatorCommandResult {
        do {
            let result = try await commandExecutor.run(
                SimulatorCommand(
                    executable: configuration.xcrunPath,
                    arguments: ["simctl"] + simctlArguments,
                    outputLimitBytes: 64 * 1_024
                ),
                timeoutNanoseconds: max(1, policy.environmentMutationTimeoutNanoseconds)
            )
            guard result.termination.succeeded else {
                IOSSimulatorBiometricsLog.native.debug(
                    "Biometrics \(operation, privacy: .private) returned a native failure for \(context.deviceID, privacy: .id); stderr=\(result.standardError, privacy: .private)"
                )
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The iOS Simulator biometric operation failed.",
                    retryable: true
                )
            }
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TrailError {
            IOSSimulatorBiometricsLog.native.debug(
                "Biometrics \(operation, privacy: .private) command failed for \(context.deviceID, privacy: .id); cause=\(error: error)"
            )
            throw error
        } catch {
            IOSSimulatorBiometricsLog.native.debug(
                "Biometrics \(operation, privacy: .private) command failed for \(context.deviceID, privacy: .id); cause=\(error: error)"
            )
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator biometric operation failed.",
                retryable: true
            )
        }
    }

    static func normalized(_ frame: ScreenRect, in viewport: ScreenRect) throws -> NormalizedRect {
        let minX = min(max(frame.x, viewport.x), viewport.x + viewport.width)
        let minY = min(max(frame.y, viewport.y), viewport.y + viewport.height)
        let maxX = min(max(frame.x + frame.width, viewport.x), viewport.x + viewport.width)
        let maxY = min(max(frame.y + frame.height, viewport.y), viewport.y + viewport.height)
        return try NormalizedRect(
            x: (minX - viewport.x) / viewport.width,
            y: (minY - viewport.y) / viewport.height,
            width: max(0, maxX - minX) / viewport.width,
            height: max(0, maxY - minY) / viewport.height
        )
    }

    /// The sheet sits centred on a phone; on an open foldable it is off centre (its glyph at
    /// about 0.36, 0.33 on the iPhone Duo in landscape), so the scan spreads sideways too.
    static let biometricScanPoints: [(x: Double, y: Double)] = [
        (0.5, 0.55), (0.5, 0.5), (0.5, 0.45), (0.5, 0.6), (0.5, 0.4),
        (0.5, 0.35), (0.5, 0.65), (0.4, 0.5), (0.6, 0.5), (0.4, 0.55), (0.6, 0.55),
        (0.36, 0.33), (0.36, 0.53), (0.4, 0.62), (0.64, 0.33), (0.64, 0.53), (0.5, 0.3),
    ]
}

extension IOSSimulatorToolsProvider {
    /// The system biometric sheet among the scanned nodes, by identifier only. Its glyph names the
    /// modality (`touchid`, measured on iOS 27.2 with the label "Touch Id"); any LocalAuthentication
    /// element alone still means a prompt is up, of a modality the scan did not reach. The brand
    /// inside the sheet's localized text ("Use o Touch ID para continuar…") is never read: text is
    /// the device's language, not a signal. A scan that lands only on the sheet's text, missing
    /// both the glyph and every LocalAuthentication identifier, reports no prompt.
    static func biometricPrompt(
        in nodes: [AccessibilityNode]
    ) -> (modality: BiometricModality, anchor: AccessibilityNode)? {
        if let node = nodes.first(where: { biometricModality(of: $0) != nil }),
           let modality = biometricModality(of: node) {
            return (modality, node)
        }
        if let node = nodes.first(where: {
            $0.identifier?.hasPrefix("com.apple.localauthentication.") == true
        }) {
            return (.unknown, node)
        }
        return nil
    }

    static func biometricModality(of node: AccessibilityNode) -> BiometricModality? {
        switch node.identifier?.lowercased() {
        case "faceid": return .face
        case "touchid": return .fingerprint
        case "opticid": return .iris
        default: return nil
        }
    }
}

private enum IOSSimulatorBiometricsLog {
    static let native = TrailLogger(.ios, "biometrics")
}
