/// Why a device has, or lacks, its physical shell.
public enum DeviceShellFrameState: String, Codable, Hashable, Sendable, CaseIterable {
    case available
    /// The person turned the frame off on purpose; never advised or repaired.
    case frameDisabled
    case skinNotDeclared
    case skinPathMissing
    case noHardwareProfile
    case configUnreadable
}

/// Why Trail cannot repair a device's missing shell on this Mac.
public enum DeviceShellFrameUnrepairableReason: String, Codable, Hashable, Sendable, CaseIterable {
    case skinNotOnThisMac
    case noHardwareProfile
    case configUnreadable
}

/// What a repair writes, shown before anything is written.
public struct DeviceShellFrameRepairPlan: Codable, Hashable, Sendable {
    public let configPath: String
    public let lines: [String]
    public let skinPath: String
    /// Present when `skinPath` is not on this Mac yet: the pinned AOSP folder of Android Studio's
    /// art the repair downloads and copies into `skinPath` first.
    public let artSource: String?

    public init(configPath: String, lines: [String], skinPath: String, artSource: String? = nil) {
        self.artSource = artSource
        self.configPath = configPath
        self.lines = lines
        self.skinPath = skinPath
    }
}

/// One device's shell diagnosis: `repair` and `unrepairableReason` are both absent exactly when
/// the shell is available.
public struct DeviceShellFrameDiagnosis: Codable, Hashable, Sendable {
    public let deviceID: String
    public let state: DeviceShellFrameState
    public let hardwareModel: String?
    public let declaredSkinPath: String?
    public let repair: DeviceShellFrameRepairPlan?
    public let unrepairableReason: DeviceShellFrameUnrepairableReason?

    /// The frame is missing and the person did not choose that.
    public var needsAttention: Bool { state != .available && state != .frameDisabled }

    /// Trail shows the frame: the declared shell is there, or the hardware profile's shell is on
    /// this Mac (or downloadable: then once downloaded, never offline) and Trail uses it without
    /// writing anything. A repair then only gives the platform's own window (the Android
    /// Emulator's) its frame.
    public var trailShowsFrame: Bool { state == .available || repair != nil }

    public init(
        deviceID: String,
        state: DeviceShellFrameState,
        hardwareModel: String? = nil,
        declaredSkinPath: String? = nil,
        repair: DeviceShellFrameRepairPlan? = nil,
        unrepairableReason: DeviceShellFrameUnrepairableReason? = nil
    ) {
        self.deviceID = deviceID
        self.state = state
        self.hardwareModel = hardwareModel
        self.declaredSkinPath = declaredSkinPath
        self.repair = repair
        self.unrepairableReason = unrepairableReason
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case state, hardwareModel, declaredSkinPath, repair, unrepairableReason
    }
}

public struct DeviceShellFrameDiagnosisReport: Codable, Hashable, Sendable {
    public let diagnosis: DeviceShellFrameDiagnosis
    public let metadata: ResponseMetadata

    public init(diagnosis: DeviceShellFrameDiagnosis, metadata: ResponseMetadata) {
        self.diagnosis = diagnosis
        self.metadata = metadata
    }
}

/// The outcome of a repair request: `applied` only when the configuration was rewritten, and
/// then `backupPath` names the untouched copy beside it.
public struct DeviceShellFrameRepairReport: Codable, Hashable, Sendable {
    public let diagnosis: DeviceShellFrameDiagnosis
    public let applied: Bool
    public let backupPath: String?
    public let metadata: ResponseMetadata

    public init(
        diagnosis: DeviceShellFrameDiagnosis,
        applied: Bool,
        backupPath: String?,
        metadata: ResponseMetadata
    ) {
        self.diagnosis = diagnosis
        self.applied = applied
        self.backupPath = backupPath
        self.metadata = metadata
    }
}
