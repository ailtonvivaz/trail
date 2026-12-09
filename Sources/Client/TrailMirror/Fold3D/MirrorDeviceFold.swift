import TrailClient
import TrailMedia

/// The fold of a foldable device, as both clients show it. `pose` is absent between poses or when
/// the daemon cannot tell two poses apart (for example flat with an orientation it did not set).
public struct MirrorDeviceFold: Hashable, Sendable {
    public var pose: FoldPoseName?
    public var panel: FoldPanel?
    /// The hinge sensor reading; nil when the guest delivered no sample.
    public var hingeAngleDegrees: Double?
    /// The physical device orientation (`DevicePhysicalOrientation` raw value); nil while unknown.
    public var physicalOrientation: String?
    /// The poses the daemon says the device can hold (a Pixel Fold has no tent); nil on a fold
    /// the client predicted itself rather than read.
    public var supportedPoses: [FoldPoseName]?

    public init(
        pose: FoldPoseName?,
        panel: FoldPanel? = nil,
        hingeAngleDegrees: Double? = nil,
        physicalOrientation: String? = nil,
        supportedPoses: [FoldPoseName]? = nil
    ) {
        self.pose = pose
        self.panel = panel
        self.hingeAngleDegrees = hingeAngleDegrees
        self.physicalOrientation = physicalOrientation
        self.supportedPoses = supportedPoses
    }

    /// The daemon's reading.
    public init(_ state: DeviceFoldState) {
        self.init(
            pose: state.pose.map(FoldPoseName.init),
            panel: FoldPanel(state.posture),
            hingeAngleDegrees: state.hingeAngleDegrees,
            physicalOrientation: state.orientation?.rawValue,
            supportedPoses: state.supportedPoses.map(FoldPoseName.init)
        )
    }
}
