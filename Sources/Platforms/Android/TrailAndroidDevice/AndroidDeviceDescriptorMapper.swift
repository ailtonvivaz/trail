import TrailRuntime

/// Pure mapping from one physical Android device's presence to a `DeviceDescriptor`.
///
/// A physical device is never `stopped`: it is `started` when a route is usable and its Android is
/// one the Runner runs on, and `unavailable` with a diagnostic when it needs something from the
/// user (authorize this computer, reconnect the cable) or cannot run Trail's Runner at all.
public enum AndroidDeviceDescriptorMapper {
    /// The lowest API level Trail's Runner installs on (`minSdk` of `android`).
    public static let minimumSDKLevel = 26

    /// `sessionRoute` is the route the live Session rides on, if any: a Session never changes route
    /// (a cable plugged in under a Wi-Fi Session leaves it on Wi-Fi), so while that route is still
    /// usable it is the one shown in use; otherwise the preferred usable route (USB first).
    public static func descriptor(
        observation: AndroidPhysicalDeviceObservation,
        sessionRoute: AndroidPhysicalRoute? = nil,
        observedMonotonicNanoseconds: UInt64
    ) throws -> DeviceDescriptor {
        let identity = observation.identity
        // adb's `model:` attribute spells spaces as underscores (`moto_g54_5G`).
        let model = identity.flatMap { nonEmpty($0.model) }
            ?? observation.model.flatMap { nonEmpty($0.replacingOccurrences(of: "_", with: " ")) }
        var runtime = "Android"
        if let release = identity.flatMap({ nonEmpty($0.releaseVersion) }) { runtime = "Android \(release)" }

        let diagnostic = unusableDiagnostic(observation)
        let state: DeviceObservedState = diagnostic == nil ? .started : .unavailable

        let liveSessionRoute = sessionRoute.flatMap { session in
            observation.routes.first {
                // A replug is a new transport id: that Session's route is over.
                $0.adbSerial == session.adbSerial && $0.transportID == session.transportID && $0.state == .device
            }
        }
        guard let shownRoute = liveSessionRoute ?? observation.activeRoute ?? observation.routes.first else {
            throw TrailError(
                code: .invalidArgument,
                message: "A physical Android device needs at least one adb route.",
                details: [.init(key: "deviceId", value: observation.deviceID.rawValue)]
            )
        }
        return try DeviceDescriptor(
            deviceID: observation.deviceID,
            platform: .android,
            environment: .physical,
            name: model ?? observation.serialNumber,
            runtime: runtime,
            hardwareModel: model,
            // The vendor's commercial name when it sets one apart from the model, else the model
            // itself, which is already the name people know (`Pixel 8`, `moto g54 5G`).
            modelName: identity.flatMap(\.marketName) ?? model,
            // `ro.product.manufacturer` as the device spells it: Redmi and POCO say "Xiaomi".
            manufacturer: identity.flatMap { nonEmpty($0.manufacturer) },
            observedState: state,
            bootIdentity: identity?.bootID,
            diagnostic: diagnostic,
            physicalConnection: PhysicalDeviceConnection(
                transports: observation.routes.map(\.transport),
                activeTransport: shownRoute.transport,
                hardwareModel: model ?? "unknown",
                // Known without asking the phone: it is set up when a network route exists.
                wirelessSetUp: observation.routes.contains { $0.transport == .network }
            ),
            observedMonotonicNanoseconds: observedMonotonicNanoseconds
        )
    }

    /// Why Trail cannot work with the device now, or nil when it can: no usable route (not
    /// authorized, offline), or an Android older than the Runner runs on. The descriptor and
    /// the adapter's power state both answer from this one rule.
    public static func unusableDiagnostic(_ observation: AndroidPhysicalDeviceObservation) -> SafeDiagnostic? {
        if let unusable = observation.diagnostic { return unusable }
        if let sdkLevel = observation.identity?.sdkLevel, sdkLevel < minimumSDKLevel {
            return PhysicalDeviceDiagnostic.osVersionUnsupported.diagnostic(
                message: "Trail needs Android 8.0 (API 26) or later on this device.",
                fields: [
                .init(key: "sdkLevel", value: String(sdkLevel)),
                .init(key: "minimumSdkLevel", value: String(minimumSDKLevel)),
                ]
            )
        }
        return nil
    }

    private static func nonEmpty(_ value: String) -> String? {
        value.isEmpty ? nil : value
    }
}
