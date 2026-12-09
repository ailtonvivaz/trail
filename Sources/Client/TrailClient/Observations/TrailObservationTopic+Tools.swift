import Foundation
import TrailAPITypes

// MARK: - Slow tool states (wave 5)
//
// Each topic is the daemon's one poll of the finite read the matching REST call does, delivered
// as a reading: the same public model that call returns, or why there is none right now.

public extension TrailObservationTopic where Value == TrailObservedReading<PerformanceSample> {
    /// The latest performance sample of the device (of `applicationID` or `processID` when
    /// named), as `samplePerformance` reads it, about every 1.5 s.
    static func performance(
        deviceID: String,
        applicationID: String? = nil,
        processID: Int? = nil
    ) -> Self {
        var parameters: [String: String] = [:]
        if let applicationID { parameters["applicationId"] = applicationID }
        if let processID { parameters["processId"] = String(processID) }
        return Self.reading(
            name: "performance",
            deviceID: deviceID,
            parameters: parameters,
            wire: Components.Schemas.PerformanceSampleResponse.self
        ) { try GeneratedModelMapper.performanceSample($0) }
    }
}

public extension TrailObservationTopic where Value == TrailObservedReading<TrailSimulatorProfile> {
    /// The Simulator's system services as `simulatorProfile` reads them; with `bundleID`, also
    /// what that installed app declares.
    static func simulatorServices(deviceID: String, bundleID: String? = nil) -> Self {
        var parameters: [String: String] = [:]
        if let bundleID { parameters["bundleId"] = bundleID }
        return Self.reading(
            name: "simulatorServices",
            deviceID: deviceID,
            parameters: parameters,
            wire: Components.Schemas.SimulatorProfileResponse.self
        ) { SimulatorProfileWireMapper.profile($0) }
    }
}

public extension TrailObservationTopic where Value == TrailObservedReading<AccessibilitySettingsResult> {
    /// The device's accessibility settings as `accessibilitySettings` reads them.
    static func accessibilitySettings(
        deviceID: String,
        mode: AccessibilitySettingsReadMode = .full
    ) -> Self {
        Self.reading(
            name: "accessibilitySettings",
            deviceID: deviceID,
            parameters: ["mode": mode.rawValue],
            wire: Components.Schemas.AccessibilitySettingsResponse.self
        ) { try GeneratedModelMapper.accessibilitySettings($0) }
    }
}

public extension TrailObservationTopic where Value == TrailObservedReading<ReactNativeStatus> {
    /// The app's React Native inspection status as `reactNativeStatus` reads it. Never opens a
    /// debugger session.
    static func reactNative(deviceID: String, applicationID: String) -> Self {
        Self.reading(
            name: "reactNative",
            deviceID: deviceID,
            parameters: ["applicationId": applicationID],
            wire: Components.Schemas.ReactNativeStatusResponse.self
        ) { try GeneratedModelMapper.reactNativeStatus($0) }
    }
}

public extension TrailObservationTopic where Value == TrailObservedReading<NetworkTrafficState> {
    /// The device's Network capture state as `networkTrafficState` reads it.
    static func networkTraffic(deviceID: String) -> Self {
        Self.reading(
            name: "networkTraffic",
            deviceID: deviceID,
            wire: Components.Schemas.NetworkTrafficStateResponse.self
        ) { try GeneratedModelMapper.networkTrafficState($0) }
    }
}

public extension TrailObservationTopic where Value == TrailObservedReading<BiometricEnrollmentResult> {
    /// The device's biometric enrollment as `biometricEnrollment` reads it; the daemon re-reads on
    /// Trail's own changes and the platform's enrollment signal.
    static func biometricEnrollment(deviceID: String) -> Self {
        Self.reading(
            name: "biometricEnrollment",
            deviceID: deviceID,
            wire: Components.Schemas.BiometricEnrollmentResponse.self
        ) { try GeneratedModelMapper.biometricEnrollment($0) }
    }
}

public extension TrailObservationTopic where Value == TrailObservedReading<ApplicationList> {
    /// The device's installed applications as `listApplications` reads them; the daemon re-reads
    /// when an application is installed, updated or removed, by anyone.
    static func applications(deviceID: String) -> Self {
        Self.reading(
            name: "applications",
            deviceID: deviceID,
            wire: Components.Schemas.ApplicationListResponse.self
        ) { try GeneratedModelMapper.applicationList($0) }
    }
}

public extension TrailObservationTopic where Value == TrailObservedReading<RegionalSettingsResult> {
    /// The device's language, region, time zone and time as `regionalSettings` reads them; the
    /// daemon re-reads after every change made through Trail (CLI, MCP, a Desktop), not after one
    /// made in the device's own Settings app.
    static func regional(deviceID: String) -> Self {
        Self.reading(
            name: "regional",
            deviceID: deviceID,
            wire: Components.Schemas.RegionalSettingsResponse.self
        ) { try OpenAPIWireClient.regionalSettingsResult($0) }
    }
}

public extension TrailObservationTopic where Value == TrailObservedReading<NetworkConditionState> {
    /// The network condition of the device's current traffic, as `networkConditionState` reads it
    ///. The daemon re-reads after every condition change made through Trail and
    /// every change of the device's traffic; unavailable without a traffic that can be shaped.
    static func networkCondition(deviceID: String) -> Self {
        Self.reading(
            name: "networkCondition",
            deviceID: deviceID,
            wire: NetworkConditionState.self
        ) { $0 }
    }
}

public extension TrailObservationTopic where Value == TrailObservedReading<HostCameraCatalogResult> {
    /// The Mac cameras the device's Camera can use as a webcam source, as `hostCameras` reads them
    ///. The daemon re-reads when a Mac camera is plugged in or out; Trail's camera
    /// grant has no notification, so subscribe again after asking macOS for it.
    static func hostCameras(deviceID: String) -> Self {
        Self.reading(
            name: "hostCameras",
            deviceID: deviceID,
            wire: HostCameraCatalogResult.self
        ) { $0 }
    }
}

public extension TrailObservationTopic where Value == TrailObservedReading<ScreenInfo> {
    /// The device's screen geometry, as `screenInfo` reads it. The daemon re-reads
    /// on every turn or fold made through Trail and on the platform's own geometry signal (a turn
    /// from the Simulator, the Emulator's window or the guest); an unchanged geometry is not sent.
    static func screenGeometry(deviceID: String) -> Self {
        Self.reading(
            name: "screenGeometry",
            deviceID: deviceID,
            wire: Components.Schemas.ScreenInfoResponse.self
        ) { try GeneratedModelMapper.screenInfo($0) }
    }
}
