import CoreGraphics
import Foundation
import TrailRuntime

protocol IOSSimulatorHostScreenGeometryResolving: Sendable {
    /// Portrait main-screen geometry of the booted Simulator, read on the host.
    func resolve() async throws -> ScreenGeometry
    /// Integrated (built-in) panels of the Simulator's device type: 2 on a foldable.
    func integratedPanelCount() async throws -> Int
}

/// Reads the main-screen pixel size and scale of the Simulator's `SimDeviceType` through the
/// in-process CoreSimulator service. This seeds the SimulatorKit stream, the device frame and the
/// presented screenshot; the framebuffer itself stays the
/// authority for the live pixel size and therefore for orientation.
struct IOSSimulatorHostScreenGeometry: IOSSimulatorHostScreenGeometryResolving {
    let udid: String
    /// The device type's geometry is static; only live-screen callers need a booted device.
    var requireBooted = true

    func resolve() async throws -> ScreenGeometry {
        try withDeviceType { deviceType in
            guard let sizeValue = deviceType.value(forKey: "mainScreenSize") as? NSValue,
                  let scaleValue = deviceType.value(forKey: "mainScreenScale") as? NSNumber
            else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "CoreSimulator does not expose the Simulator main-screen geometry."
                )
            }
            return try Self.geometry(pixelSize: sizeValue.sizeValue, scale: scaleValue.doubleValue)
        }
    }

    func integratedPanelCount() async throws -> Int {
        try withDeviceType { deviceType in
            try Self.integratedPanelCount(capabilities: deviceType.value(forKey: "capabilities"))
        }
    }

    /// `SimDeviceType.capabilities` is the device type's `capabilities.plist`; its `displays`
    /// list names every display port, of which only `integrated` ones are panels.
    ///
    /// `displays` arrived with Xcode 27's device type profiles, together with the multi-panel
    /// devices it exists to describe. Xcode 26's profiles have no such key and no foldable to
    /// describe — measured with both profile sets side by side on one Mac: the key is
    /// absent at profile version 381 and present at 405, for the same iPhone 17 Pro. Its absence
    /// therefore means one integrated panel, not a device type Trail failed to read.
    ///
    /// The shape of the data decides this, never the Xcode version number: the Xcode driving the
    /// simulator is not always the one the person selected (`matchedToSimulator`), so a version
    /// comparison here would be asking the wrong object.
    static func integratedPanelCount(capabilities: Any?) throws -> Int {
        guard let root = capabilities as? [String: Any],
              let inner = root["capabilities"] as? [String: Any]
        else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "CoreSimulator does not expose the Simulator device capabilities."
            )
        }
        guard let displays = inner["displays"] as? [[String: Any]] else { return 1 }
        let count = displays.count { $0["displayType"] as? String == "integrated" }
        guard count > 0 else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "CoreSimulator reported no integrated Simulator display."
            )
        }
        return count
    }

    /// The biometric sensor the device type declares (`pearl-id` / `touch-id` in its
    /// `capabilities.plist`): the iPhone Duo and SE have Touch ID, the rest Face ID.
    func biometricHardware() throws -> IOSSimulatorBiometricHardware {
        try withDeviceType { deviceType in
            try Self.biometricHardware(capabilities: deviceType.value(forKey: "capabilities"))
        }
    }

    static func biometricHardware(capabilities: Any?) throws -> IOSSimulatorBiometricHardware {
        guard let root = capabilities as? [String: Any],
              let inner = root["capabilities"] as? [String: Any]
        else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "CoreSimulator does not expose the Simulator device capabilities."
            )
        }
        if inner["pearl-id"] as? Bool == true { return .faceID }
        if inner["touch-id"] as? Bool == true { return .touchID }
        return .none
    }

    private func withDeviceType<Value>(_ body: (NSObject) throws -> Value) throws -> Value {
        let frameworks: IOSSimulatorPrivateFrameworks
        do {
            frameworks = try IOSSimulatorPrivateFrameworks.loadActive(includingSimulatorKit: false)
        } catch {
            throw error.trailError(code: .capabilityUnavailable)
        }
        defer { frameworks.close() }
        let device = try IOSSimulatorCoreSimulatorDevice.resolve(
            udid: udid,
            toolchain: frameworks.toolchain,
            requireBooted: requireBooted,
            unavailableCode: .capabilityUnavailable
        )
        guard let deviceType = device.value(forKey: "deviceType") as? NSObject else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "CoreSimulator does not expose the Simulator device type."
            )
        }
        return try body(deviceType)
    }

    static func geometry(pixelSize: CGSize, scale: Double) throws -> ScreenGeometry {
        let width = Int(pixelSize.width.rounded())
        let height = Int(pixelSize.height.rounded())
        guard width > 0, height > 0, scale.isFinite, scale > 0 else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "CoreSimulator reported an empty Simulator main-screen geometry."
            )
        }
        return try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0,
                y: 0,
                width: Double(width) / scale,
                height: Double(height) / scale
            ),
            pixelSize: ScreenPixelSize(width: width, height: height),
            scale: scale
        )
    }
}

/// The biometric sensor of a Simulator device type.
public enum IOSSimulatorBiometricHardware: Sendable, Equatable {
    case faceID
    case touchID
    case none

    /// Read from the device type through the in-process CoreSimulator service; booting is not
    /// required, the device type is static.
    public static func resolve(udid: String) throws -> IOSSimulatorBiometricHardware {
        try IOSSimulatorHostScreenGeometry(udid: udid, requireBooted: false).biometricHardware()
    }
}
