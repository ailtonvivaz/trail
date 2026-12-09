/// Why a device has, or lacks, its physical shell, read from host metadata alone.
///
/// The codes are stable: every surface (Desktop, CLI, MCP, Doctor) shows the same answer.
public enum DeviceShellFrameState: String, Codable, Sendable, CaseIterable {
    /// The device declares a shell and its layout is on this Mac.
    case available
    /// The person turned the frame off (Android Studio's "Enable device frame" unchecked:
    /// `skin.path=_no_skin` or a bare resolution). A choice, never advised or repaired.
    case frameDisabled
    /// The device declares no shell (an Android AVD created by `avdmanager` has no `skin.path`).
    case skinNotDeclared
    /// The device declares a shell whose folder has no layout on this Mac.
    case skinPathMissing
    /// The device has no hardware profile to pick a shell by (no `hw.device.name`).
    case noHardwareProfile
    /// The device's configuration could not be read.
    case configUnreadable
}

/// Why a device without a shell cannot be repaired by Trail on this Mac.
public enum DeviceShellFrameUnrepairableReason: String, Codable, Sendable, CaseIterable {
    /// The artwork for the device's hardware profile is not installed on this Mac.
    case skinNotOnThisMac
    /// Without a hardware profile there is no artwork to point at.
    case noHardwareProfile
    /// The configuration could not be read, so it is not rewritten either.
    case configUnreadable
}

/// What a repair would write, shown before anything is written.
public struct DeviceShellFrameRepairPlan: Codable, Sendable, Hashable {
    /// The configuration file the repair rewrites.
    public let configPath: String
    /// The lines the configuration ends with, in order (`key=value`).
    public let lines: [String]
    /// The shell folder the lines point at.
    public let skinPath: String
    /// Present when `skinPath` is not on this Mac yet: the pinned public folder of Android
    /// Studio's art (AOSP) the repair copies into `skinPath` first. Trail's own mirror already
    /// downloads it on demand, without a repair.
    public let artSource: String?

    public init(configPath: String, lines: [String], skinPath: String, artSource: String? = nil) {
        self.configPath = configPath
        self.lines = lines
        self.skinPath = skinPath
        self.artSource = artSource
    }
}

/// One device's shell diagnosis. `repair` and `unrepairableReason` are both absent exactly when
/// the shell is available or deliberately disabled (`needsAttention` false).
public struct DeviceShellFrameDiagnosis: Codable, Sendable, Hashable {
    public let deviceID: DeviceID
    public let state: DeviceShellFrameState
    /// The platform's hardware profile the shell is picked by (`hw.device.name`), when declared.
    public let hardwareModel: String?
    /// The shell path the device declares, when it declares one.
    public let declaredSkinPath: String?
    public let repair: DeviceShellFrameRepairPlan?
    public let unrepairableReason: DeviceShellFrameUnrepairableReason?

    /// The configuration lacks a usable shell and the person did not choose that: worth a Doctor
    /// advisory, because the platform's own window (the Android Emulator's) shows no frame.
    public var needsAttention: Bool { state != .available && state != .frameDisabled }

    /// Trail shows the frame: the declared shell is there, or the shell for the hardware profile
    /// is on this Mac or downloadable (the one a repair would point at), which Trail uses on its
    /// own without writing anything. The repair then only matters for the platform's own window.
    /// A plan with `artSource` shows it only once that art is downloaded (never offline).
    public var trailShowsFrame: Bool { state == .available || repair != nil }

    public init(
        deviceID: DeviceID,
        state: DeviceShellFrameState,
        hardwareModel: String? = nil,
        declaredSkinPath: String? = nil,
        repair: DeviceShellFrameRepairPlan? = nil,
        unrepairableReason: DeviceShellFrameUnrepairableReason? = nil
    ) throws {
        switch state {
        case .available, .frameDisabled:
            guard repair == nil, unrepairableReason == nil else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "An available or deliberately disabled shell has neither a repair nor an unrepairable reason.",
                    details: [.init(key: "deviceId", value: deviceID.rawValue)]
                )
            }
        case .skinNotDeclared, .skinPathMissing, .noHardwareProfile, .configUnreadable:
            guard (repair == nil) != (unrepairableReason == nil) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "A missing shell has exactly one of a repair or an unrepairable reason.",
                    details: [.init(key: "deviceId", value: deviceID.rawValue)]
                )
            }
        }
        self.deviceID = deviceID
        self.state = state
        self.hardwareModel = hardwareModel
        self.declaredSkinPath = declaredSkinPath
        self.repair = repair
        self.unrepairableReason = unrepairableReason
    }
}

/// The outcome of a repair request.
public struct DeviceShellFrameRepairResult: Codable, Sendable, Hashable {
    /// The diagnosis after the request: `available` once applied.
    public let diagnosis: DeviceShellFrameDiagnosis
    /// True only when the configuration was rewritten. False for an unconfirmed request (the
    /// plan is in `diagnosis.repair`) and for a shell that was already available.
    public let applied: Bool
    /// The untouched copy of the configuration taken before rewriting it.
    public let backupPath: String?

    public init(diagnosis: DeviceShellFrameDiagnosis, applied: Bool, backupPath: String?) throws {
        guard applied == (backupPath != nil) else {
            throw TrailError(
                code: .invalidArgument,
                message: "A backup path is reported exactly when a repair was applied.",
                details: [.init(key: "deviceId", value: diagnosis.deviceID.rawValue)]
            )
        }
        self.diagnosis = diagnosis
        self.applied = applied
        self.backupPath = backupPath
    }
}

/// Optional adapter capability: explain why a device's configuration declares no usable
/// physical shell and, with the person's explicit confirmation, rewrite it so the platform's own
/// window has one too.
///
/// Trail's mirror needs neither: it uses the hardware profile's shell on its own. Diagnosis is
/// read-only, and `repairShellFrame` writes only when `confirmed` is true, keeping a backup of
/// what it replaces.
public protocol DeviceShellFrameRepairing: Sendable {
    func diagnoseShellFrame(_ deviceID: DeviceID) async throws -> DeviceShellFrameDiagnosis
    func repairShellFrame(_ deviceID: DeviceID, confirmed: Bool) async throws -> DeviceShellFrameRepairResult
}

/// Optional adapter capability: shell art Trail downloads on demand into its data folder (the
/// Android Emulator's hardware profiles without a local skin get Android Studio's art from AOSP).
///
/// Resolving a frame never waits on the network: it starts the download and answers without the
/// shell; the art's arrival is announced here, so a client resolves the frame again (and a fold's
/// 3D model loads) on that push instead of polling.
public protocol DeviceShellArtProviding: Sendable {
    /// The hardware profiles whose art is downloaded now, sorted.
    func downloadedShellArt() async -> [String]
    /// Yields after each download that lands; the observer reads `downloadedShellArt` again.
    func shellArtChanges() -> AsyncStream<Void>
}
