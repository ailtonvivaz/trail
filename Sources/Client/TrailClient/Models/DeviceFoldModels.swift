/// Which panel of a foldable device is lit (`folded` lights the cover).
public enum DevicePosture: String, Codable, Hashable, Sendable, CaseIterable {
    case folded
    case unfolded
}

/// Display a geometry was measured on. `panelCount > 1` marks a foldable. Viewport and pixels are
/// upright; `contentRotation` clockwise quarter turns bring `nativePixelSize` (the shape of raw
/// stream frames) upright.
public struct ScreenDisplay: Codable, Hashable, Sendable {
    public let identifier: Int
    public let panelCount: Int
    public let posture: DevicePosture?
    public let nativePixelSize: ScreenPixelSize
    public let contentRotation: Int

    public init(
        identifier: Int,
        panelCount: Int,
        posture: DevicePosture?,
        nativePixelSize: ScreenPixelSize,
        contentRotation: Int
    ) {
        self.identifier = identifier
        self.panelCount = panelCount
        self.posture = posture
        self.nativePixelSize = nativePixelSize
        self.contentRotation = contentRotation
    }

    public var isFoldable: Bool { panelCount > 1 }
}

/// A named physical pose of a foldable device (Apple's iPhone Duo poses): the shape of the fold,
/// apart from how the device is held (its orientation). The daemon owns the presets (hinge
/// angle, lit panel and, for `tent` and `laptop`, the orientation they are put down in) and
/// reports which one the device rests in, however it is held.
public enum DevicePose: String, Codable, Hashable, Sendable, CaseIterable {
    case closed
    case tent
    case laptop
    case book
    case open
}

public struct DeviceFoldState: Codable, Hashable, Sendable {
    public let posture: DevicePosture
    /// Absent when the guest delivered no hinge sample.
    public let hingeAngleDegrees: Double?
    public let displayIdentifier: Int
    public let panelCount: Int
    /// The physical device orientation: the one the Session set, else the one the platform
    /// reports for the lit panel; absent while unknown.
    public let orientation: DevicePhysicalOrientation?
    /// The named pose the device rests in, however it is held; absent between poses.
    public let pose: DevicePose?
    /// The poses this device can hold, in `DevicePose` order (a Pixel Fold has no tent); a
    /// change to any other is refused. Clients offer only these.
    public let supportedPoses: [DevicePose]

    public init(
        posture: DevicePosture,
        hingeAngleDegrees: Double?,
        displayIdentifier: Int,
        panelCount: Int,
        orientation: DevicePhysicalOrientation? = nil,
        pose: DevicePose? = nil,
        supportedPoses: [DevicePose]
    ) {
        self.posture = posture
        self.hingeAngleDegrees = hingeAngleDegrees
        self.displayIdentifier = displayIdentifier
        self.panelCount = panelCount
        self.orientation = orientation
        self.pose = pose
        self.supportedPoses = supportedPoses
    }
}

/// Where an explicit fold change moves the hinge: a posture (folded 0°, unfolded 180°), a named
/// pose (its hinge angle, and the orientation of `tent` and `laptop`) — both waiting for their
/// panel to light — or any angle in `0...180`.
public enum DeviceFoldTarget: Hashable, Sendable {
    case posture(DevicePosture)
    case pose(DevicePose)
    case angle(Double)
}

public struct DeviceFoldResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let state: DeviceFoldState
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        state: DeviceFoldState,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.state = state
        self.metadata = metadata
    }
}

public struct DeviceFoldChangeResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let sequence: UInt64
    public let before: DeviceFoldState
    /// A posture or pose target lit its panel; one that does not light fails `timeout` instead.
    public let after: DeviceFoldState
    public let durationMilliseconds: Int
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        sequence: UInt64,
        before: DeviceFoldState,
        after: DeviceFoldState,
        durationMilliseconds: Int,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.sequence = sequence
        self.before = before
        self.after = after
        self.durationMilliseconds = durationMilliseconds
        self.metadata = metadata
    }
}

/// A turn the device took (`changeDeviceOrientation`): the Session mutation that
/// carried it. The guest redraws for it and the screen geometry reports it a moment later.
public struct DeviceOrientationChangeResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let sequence: UInt64
    public let orientation: DevicePhysicalOrientation
    public let durationMilliseconds: Int
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        sequence: UInt64,
        orientation: DevicePhysicalOrientation,
        durationMilliseconds: Int,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.sequence = sequence
        self.orientation = orientation
        self.durationMilliseconds = durationMilliseconds
        self.metadata = metadata
    }
}
