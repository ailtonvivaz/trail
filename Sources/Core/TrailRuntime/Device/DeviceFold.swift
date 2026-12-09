/// A named physical pose of a foldable device (Apple's iPhone Duo poses).
///
/// A pose is the shape of the fold: a hinge angle and the panel the platform lights there. How
/// the device is held is its orientation, apart from the pose: `open` held portrait shows the
/// Duo's inner panel wide and held on its side tall. `tent` and `laptop` are put down on their
/// side, so they turn the device to their own orientation unless the change asks for another;
/// every other pose leaves the device held as it is.
public enum DevicePose: String, Codable, Sendable, Hashable, CaseIterable {
    /// 0°: the cover is lit.
    case closed
    /// Partly open and standing on its edges, hinge on top: the cover is lit, in landscape.
    case tent
    /// Opened like a laptop, the lower half flat: the inner panel is lit, in landscape.
    case laptop
    /// Opened like a book: the inner panel is lit.
    case book
    /// Flat: the inner panel is lit.
    case open

    public var preset: DevicePosePreset {
        switch self {
        case .closed: DevicePosePreset(hingeAngleDegrees: 0, orientation: nil, litPanel: .folded)
        case .tent: DevicePosePreset(hingeAngleDegrees: 50, orientation: .landscapeLeft, litPanel: .folded)
        case .laptop: DevicePosePreset(hingeAngleDegrees: 110, orientation: .landscapeLeft, litPanel: .unfolded)
        case .book: DevicePosePreset(hingeAngleDegrees: 130, orientation: nil, litPanel: .unfolded)
        case .open: DevicePosePreset(hingeAngleDegrees: 180, orientation: nil, litPanel: .unfolded)
        }
    }

    /// The pose whose preset the reading rests in: the hinge within
    /// `DevicePosePreset.matchToleranceDegrees` and the same lit panel, however the device is
    /// held. `nil` without a hinge reading or between poses.
    public static func matching(posture: DevicePosture, hingeAngleDegrees: Double?) -> DevicePose? {
        guard let hingeAngleDegrees else { return nil }
        return allCases.first { pose in
            let preset = pose.preset
            return preset.litPanel == posture
                && abs(preset.hingeAngleDegrees - hingeAngleDegrees) <= DevicePosePreset.matchToleranceDegrees
        }
    }
}

public struct DevicePosePreset: Sendable, Hashable {
    /// Half the gap between the closest presets (laptop 110°, book 130°), minus margin.
    public static let matchToleranceDegrees = 6.0

    public let hingeAngleDegrees: Double
    /// The orientation the pose turns the device to; `nil` leaves it held as it is.
    public let orientation: DevicePhysicalOrientation?
    /// The panel the platform lights in this pose.
    public let litPanel: DevicePosture

    /// A cover-lit pose above the closed angle is reached opening from the closed fold: the
    /// platform lights panels with hysteresis, so coming down from open keeps the inner panel lit
    /// until well below the angle.
    public var isReachedFromClosed: Bool {
        litPanel == .folded && hingeAngleDegrees > DeviceFoldTarget.foldedAngleDegrees
    }
}

/// The fold of a multi-panel device (iPhone Duo).
///
/// `posture` names the lit panel and is the authority for geometry; the hinge angle is the
/// sensor reading the platform reports, `nil` when the guest delivers no sample. The angle alone
/// never names the panel: the platform lights panels with hysteresis. `orientation` is the
/// physical device orientation: the one this Session set, else the one the platform reports for
/// the lit panel; `nil` while unknown. `supportedPoses` are the poses this device can hold, in
/// `DevicePose` order: a pose outside them is refused (`capability_unavailable`,
/// `reason=pose_unreachable`), so a client offers only these.
public struct DeviceFoldState: Codable, Sendable, Hashable {
    public let posture: DevicePosture
    public let hingeAngleDegrees: Double?
    public let displayIdentifier: Int
    public let panelCount: Int
    public let orientation: DevicePhysicalOrientation?
    public let supportedPoses: [DevicePose]

    /// The named pose the device rests in, however it is held (`DevicePose.matching`).
    public var pose: DevicePose? {
        DevicePose.matching(posture: posture, hingeAngleDegrees: hingeAngleDegrees)
    }

    public init(
        posture: DevicePosture,
        hingeAngleDegrees: Double?,
        displayIdentifier: Int,
        panelCount: Int,
        orientation: DevicePhysicalOrientation? = nil,
        supportedPoses: [DevicePose]
    ) throws {
        guard panelCount > 1, displayIdentifier >= 0 else {
            throw TrailError(
                code: .protocolMismatch,
                message: "A fold state requires a multi-panel display identity."
            )
        }
        if let hingeAngleDegrees {
            guard hingeAngleDegrees.isFinite, (-1 ... 181).contains(hingeAngleDegrees) else {
                throw TrailError(
                    code: .protocolMismatch,
                    message: "The reported hinge angle is out of range."
                )
            }
        }
        self.posture = posture
        self.hingeAngleDegrees = hingeAngleDegrees
        self.displayIdentifier = displayIdentifier
        self.panelCount = panelCount
        self.orientation = orientation
        let supported = Set(supportedPoses)
        self.supportedPoses = DevicePose.allCases.filter(supported.contains)
    }
}

/// Where an explicit fold change moves the hinge.
public enum DeviceFoldTarget: Sendable, Hashable {
    /// `folded` closes the hinge (0°), `unfolded` opens it flat (180°). The device orientation is
    /// left as it is. The change waits until the platform lights the matching panel.
    case posture(DevicePosture)
    /// A named pose: its hinge angle and, for a pose put down on its side, its device
    /// orientation. The change waits until the platform lights the pose's panel.
    case pose(DevicePose)
    /// Any angle in `0...180`. The platform decides which panel it lights.
    case angle(Double)

    public static let foldedAngleDegrees = 0.0
    public static let unfoldedAngleDegrees = 180.0

    public var angleDegrees: Double {
        switch self {
        case .posture(.folded): Self.foldedAngleDegrees
        case .posture(.unfolded): Self.unfoldedAngleDegrees
        case let .pose(pose): pose.preset.hingeAngleDegrees
        case let .angle(degrees): degrees
        }
    }

    public var expectedPosture: DevicePosture? {
        switch self {
        case let .posture(posture): posture
        case let .pose(pose): pose.preset.litPanel
        case .angle: nil
        }
    }

    /// The physical orientation the change sets; `nil` leaves it as it is.
    public var orientation: DevicePhysicalOrientation? {
        if case let .pose(pose) = self { return pose.preset.orientation }
        return nil
    }

    /// True when the hinge must pass through the closed fold first (`isReachedFromClosed`).
    public var isReachedFromClosed: Bool {
        if case let .pose(pose) = self { return pose.preset.isReachedFromClosed }
        return false
    }
}

public struct DeviceFoldChangeRequest: Sendable, Hashable {
    /// Slower than Device Hub's ~800 ms: the 3D mirror plays the same sweep, and the guest's
    /// picture of the new pose arrives about as it ends.
    public static let defaultSweepMilliseconds: UInt64 = 1_500
    public static let maximumSweepMilliseconds: UInt64 = 5_000

    public let target: DeviceFoldTarget
    public let sweepMilliseconds: UInt64
    /// The physical orientation the change leaves the device in: the one asked for, else the
    /// pose's own; `nil` (a posture, an angle or a pose without one, with none asked) leaves it
    /// held as it is.
    public let orientation: DevicePhysicalOrientation?

    public init(
        target: DeviceFoldTarget,
        orientation: DevicePhysicalOrientation? = nil,
        sweepMilliseconds: UInt64 = DeviceFoldChangeRequest.defaultSweepMilliseconds
    ) throws {
        if let orientation {
            let holdable: Set<DevicePhysicalOrientation> = [
                .portrait, .portraitUpsideDown, .landscapeLeft, .landscapeRight,
            ]
            guard holdable.contains(orientation) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "A fold change holds the device upright or on its side only.",
                    details: [.init(key: "orientation", value: orientation.rawValue)]
                )
            }
        }
        if case let .angle(degrees) = target {
            guard degrees.isFinite, (0 ... 180).contains(degrees) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The hinge angle must be within 0...180 degrees.",
                    details: [.init(key: "angleDegrees", value: String(degrees))]
                )
            }
        }
        guard sweepMilliseconds <= Self.maximumSweepMilliseconds else {
            throw TrailError(
                code: .invalidArgument,
                message: "The hinge sweep duration is longer than the supported bound.",
                details: [
                    .init(key: "maximumMilliseconds", value: String(Self.maximumSweepMilliseconds))
                ]
            )
        }
        self.target = target
        self.sweepMilliseconds = sweepMilliseconds
        self.orientation = orientation ?? target.orientation
    }
}

/// A continuous drive of a foldable: the value is applied at once, with no sweep and no wait for
/// a panel to light (the guest lights panels with its own hysteresis). For live controls (a hinge
/// slider); poses and postures stay finite `DeviceFoldChangeRequest`s. Turning the device is not
/// a fold drive: every device turns through `DeviceOrientationConnection`.
public enum DeviceFoldDrive: Sendable, Hashable {
    case hinge(degrees: Double)

    public func validated() throws -> DeviceFoldDrive {
        switch self {
        case let .hinge(degrees):
            guard degrees.isFinite, (0 ... 180).contains(degrees) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The hinge angle must be within 0...180 degrees.",
                    details: [.init(key: "angleDegrees", value: String(degrees))]
                )
            }
        }
        return self
    }
}

public struct DeviceFoldReceipt: Codable, Sendable, Hashable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let sequence: UInt64
    public let before: DeviceFoldState
    /// When the target named a panel (posture or pose), the platform lit it: a change whose
    /// panel does not light in time fails `timeout` instead.
    public let after: DeviceFoldState
    public let durationNanoseconds: UInt64

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        sequence: UInt64,
        before: DeviceFoldState,
        after: DeviceFoldState,
        durationNanoseconds: UInt64
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.sequence = sequence
        self.before = before
        self.after = after
        self.durationNanoseconds = durationNanoseconds
    }
}

public struct DeviceFoldObservation: Codable, Sendable, Hashable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let state: DeviceFoldState

    public init(deviceID: DeviceID, sessionID: String, generation: UInt64, state: DeviceFoldState) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.state = state
    }
}

/// Platform capability of a Session whose device may fold. Reading on a single-panel device and
/// changing the fold there fail `capability_unavailable`.
public protocol DeviceFoldConnection: DeviceSessionConnection {
    func foldState() async throws -> DeviceFoldState

    /// Moves the hinge (and, for a pose, sets the device orientation). Explicit only; the Runtime
    /// never folds a device implicitly. Fails `timeout` when a named panel does not light in time.
    func changeFold(_ request: DeviceFoldChangeRequest) async throws -> DeviceFoldState

    /// Applies a continuous drive at once and returns without waiting for the guest to react.
    func driveFold(_ drive: DeviceFoldDrive) async throws
}
