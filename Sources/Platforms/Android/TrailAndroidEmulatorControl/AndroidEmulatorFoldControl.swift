import Foundation

/// A foldable's posture as the Emulator's physical model holds it (`Posture.PostureValue`). The
/// Emulator derives it from the hinge angle through the AVD's posture ranges (Pixel Fold:
/// 0–30° closed, 30–150° half opened, 150–180° opened).
public enum AndroidEmulatorPosture: Sendable, Hashable, CaseIterable {
    case closed
    case halfOpened
    case opened
    /// Fold-out devices only (the generic 8" profile).
    case flipped
    case tent
}

/// The device's rotation in degrees around x, y and z, as the Emulator's physical model holds it.
/// This is the PHYSICAL orientation (what the accelerometer reports), read on the host without the
/// guest's lag; the interface rotation the guest chose is a separate fact.
public struct AndroidEmulatorRotation: Sendable, Hashable {
    public let x: Double
    public let y: Double
    public let z: Double

    public init(x: Double, y: Double, z: Double) {
        self.x = x
        self.y = y
        self.z = z
    }
}

/// The calls a Session makes on a foldable Emulator's physical model.
public protocol AndroidEmulatorFoldControlling: Sendable {
    /// Hinge 0 in degrees, exactly as last set (no sensor noise or delay).
    func hingeAngle() async throws -> Double
    /// Applies the angle at once (`STEP`): a sweep is the caller sending successive angles, so the
    /// curve is Trail's and not the Emulator's smoothing.
    func setHingeAngle(_ degrees: Double) async throws
    /// nil when the model reports no posture (a device without a hinge).
    func posture() async throws -> AndroidEmulatorPosture?
    func setPosture(_ posture: AndroidEmulatorPosture) async throws
    func rotation() async throws -> AndroidEmulatorRotation
    func setRotation(_ rotation: AndroidEmulatorRotation) async throws
    /// The current posture on subscription, then every change — including changes made outside
    /// Trail (the Emulator's own window, another client). Ends when the connection closes.
    func postureChanges() -> AsyncThrowingStream<AndroidEmulatorPosture?, any Error>
}
