import Foundation
import TrailAPITypes

// MARK: - The screen gate and its parts

/// The daemon's `screenGate` topic carries three readings in one object (protected screen, device
/// lock, biometric prompt); each part below observes the same topic and reads only its member.
/// Every subscription of a part is the one shared `screenGate` observation in the daemon.
private struct ScreenGateProtectedScreenWire: Decodable {
    let protectedScreen: TrailObservedReadingWire<Components.Schemas.ProtectedScreenResponse>
}

private struct ScreenGateDeviceLockWire: Decodable {
    let deviceLock: TrailObservedReadingWire<Components.Schemas.SessionProbeResponse>
}

private struct ScreenGateBiometricPromptWire: Decodable {
    let biometricPrompt: TrailObservedReadingWire<Components.Schemas.BiometricPromptResponse>
}

extension TrailObservationTopic {
    static var screenGateName: String { "screenGate" }

    /// One part of the `screenGate` topic as a reading.
    static func screenGatePart<PartWire: Decodable & SendableMetatype, Wire: Decodable, Reading: Sendable>(
        deviceID: String,
        wire: PartWire.Type,
        part: @escaping @Sendable (PartWire) -> TrailObservedReadingWire<Wire>,
        map: @escaping @Sendable (Wire) throws -> Reading
    ) -> TrailObservationTopic<TrailObservedReading<Reading>> where Value == TrailObservedReading<Reading> {
        let name = screenGateName
        return TrailObservationTopic<TrailObservedReading<Reading>>(
            name: name,
            deviceID: deviceID,
            wire: PartWire.self
        ) { gate in
            try screenGateReading(part(gate), map: map)
        }
    }
}

/// One wire reading of the `screenGate` topic as a public reading.
private func screenGateReading<Wire: Decodable, Reading: Sendable>(
    _ reading: TrailObservedReadingWire<Wire>,
    map: (Wire) throws -> Reading
) throws -> TrailObservedReading<Reading> {
    switch reading.state {
    case .available:
        guard let data = reading.data else { throw TrailObservationDecoding.error("screenGate") }
        return .available(try map(data))
    case .unavailable:
        guard let error = reading.error else { throw TrailObservationDecoding.error("screenGate") }
        return .unavailable(GeneratedModelMapper.clientError(error))
    }
}

/// The whole `screenGate` topic: what on screen stands between the user and the app, the three
/// readings the daemon sends together whenever any of them changes. `trail observe screenGate` and
/// `wait_for_state_change` read it whole; the Desktop reads each part on its own.
public struct ScreenGate: Sendable, Equatable {
    public let protectedScreen: TrailObservedReading<ProtectedScreenResult>
    public let deviceLock: TrailObservedReading<SessionProbeResult>
    public let biometricPrompt: TrailObservedReading<BiometricPromptResult>

    public init(
        protectedScreen: TrailObservedReading<ProtectedScreenResult>,
        deviceLock: TrailObservedReading<SessionProbeResult>,
        biometricPrompt: TrailObservedReading<BiometricPromptResult>
    ) {
        self.protectedScreen = protectedScreen
        self.deviceLock = deviceLock
        self.biometricPrompt = biometricPrompt
    }
}

private struct ScreenGateWire: Decodable {
    let protectedScreen: TrailObservedReadingWire<Components.Schemas.ProtectedScreenResponse>
    let deviceLock: TrailObservedReadingWire<Components.Schemas.SessionProbeResponse>
    let biometricPrompt: TrailObservedReadingWire<Components.Schemas.BiometricPromptResponse>
}

public extension TrailObservationTopic where Value == ScreenGate {
    /// The device's `screenGate` topic whole: protected screen, device lock and biometric prompt.
    static func screenGate(deviceID: String) -> Self {
        Self(name: screenGateName, deviceID: deviceID, wire: ScreenGateWire.self) { gate in
            ScreenGate(
                protectedScreen: try screenGateReading(gate.protectedScreen) {
                    try GeneratedModelMapper.protectedScreenResult($0)
                },
                deviceLock: try screenGateReading(gate.deviceLock) { try GeneratedModelMapper.probe($0) },
                biometricPrompt: try screenGateReading(gate.biometricPrompt) {
                    try GeneratedModelMapper.biometricPrompt($0)
                }
            )
        }
    }
}

public extension TrailObservationTopic where Value == TrailObservedReading<ProtectedScreenResult> {
    /// The protected screen the device shows, as `protectedScreenResult(deviceID:)` reads it: the
    /// `screenGate` part the daemon reads on the device's screen change signal.
    static func protectedScreen(deviceID: String) -> Self {
        screenGatePart(deviceID: deviceID, wire: ScreenGateProtectedScreenWire.self, part: \.protectedScreen) {
            try GeneratedModelMapper.protectedScreenResult($0)
        }
    }
}

public extension TrailObservationTopic where Value == TrailObservedReading<SessionProbeResult> {
    /// The device's lock through the Session probe `probeSession(deviceID:)` does: the
    /// `screenGate` part. The probe never drives the Runner.
    static func deviceLock(deviceID: String) -> Self {
        screenGatePart(deviceID: deviceID, wire: ScreenGateDeviceLockWire.self, part: \.deviceLock) {
            try GeneratedModelMapper.probe($0)
        }
    }
}

public extension TrailObservationTopic where Value == TrailObservedReading<BiometricPromptResult> {
    /// The biometric prompt on screen, as `detectBiometricPrompt(deviceID:)` reads it: the
    /// `screenGate` part.
    static func biometricPrompt(deviceID: String) -> Self {
        screenGatePart(deviceID: deviceID, wire: ScreenGateBiometricPromptWire.self, part: \.biometricPrompt) {
            try GeneratedModelMapper.biometricPrompt($0)
        }
    }
}
