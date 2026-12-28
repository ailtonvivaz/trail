public struct MicrophoneSelection: Codable, Hashable, Sendable {
    public let source: String
    public let applicationID: String?
    public let path: String?
    public let loop: Bool?
    public let text: String?
    public let voice: String?
    public let language: String?
    /// The Mac's input a host source plays, by its ID; nil follows the Mac's default input.
    public let input: String?

    /// The most characters speech plays.
    public static let speechLimit = 256

    public init(
        source: String,
        applicationID: String? = nil,
        path: String? = nil,
        loop: Bool? = nil,
        text: String? = nil,
        voice: String? = nil,
        language: String? = nil,
        input: String? = nil
    ) {
        self.source = source
        self.applicationID = applicationID
        self.path = path
        self.loop = loop
        self.text = text
        self.voice = voice
        self.language = language
        self.input = input
    }

    private enum CodingKeys: String, CodingKey {
        case source, path, loop, text, voice, language, input
        case applicationID = "applicationId"
    }
}

/// The live level of one of the Mac's inputs (topic `microphoneInputLevel`), or why it cannot be read.
public struct MicrophoneInputLevel: Codable, Equatable, Sendable {
    /// 0...1, ten readings a second.
    public let level: Double?
    /// `microphone_permission_denied`, `input_gone` or `unavailable`.
    public let unavailableReason: String?

    public init(level: Double? = nil, unavailableReason: String? = nil) {
        self.level = level
        self.unavailableReason = unavailableReason
    }
}

/// One of the Mac's audio inputs, as macOS names it.
public struct MicrophoneInput: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// A source kept for an app: pinned until deleted, or one of the few the app heard most recently
/// (unpinned, recorded and named by the daemon).
public struct MicrophonePreset: Codable, Hashable, Sendable, Identifiable {
    /// Send an empty identifier when creating a new preset.
    public let id: String
    public let name: String
    public let selection: MicrophoneSelection
    public let pinned: Bool
    /// When the app last heard it, in seconds since the Unix epoch.
    public let usedAt: Double?

    public init(id: String = "", name: String, selection: MicrophoneSelection, pinned: Bool = true, usedAt: Double? = nil) {
        self.id = id
        self.name = name
        self.selection = selection
        self.pinned = pinned
        self.usedAt = usedAt
    }
}

public struct MicrophonePresetCollection: Codable, Hashable, Sendable {
    public let applicationID: String
    public let presets: [MicrophonePreset]

    public init(applicationID: String, presets: [MicrophonePreset]) {
        self.applicationID = applicationID
        self.presets = presets
    }

    private enum CodingKeys: String, CodingKey {
        case applicationID = "applicationId"
        case presets
    }
}

/// Whether Trail Microphone, the virtual input simulators use for file and speech sources, is installed.
public struct MicrophoneDriverState: Codable, Equatable, Sendable {
    public enum Status: String, Codable, CaseIterable, Equatable, Sendable {
        case installed
        case missing
        case outdated
        case notLoaded = "not_loaded"
    }

    /// An open iOS Simulator, by device ID and name.
    public struct Simulator: Codable, Hashable, Sendable, Identifiable {
        public let deviceID: String
        public let name: String
        public var id: String { deviceID }

        public init(deviceID: String, name: String) {
            self.deviceID = deviceID
            self.name = name
        }
    }

    public let status: Status
    /// Open iOS simulators. Installing or removing the driver restarts Core Audio, which leaves each
    /// of them without sound until it restarts.
    public let openSimulators: [Simulator]
    /// Open iOS simulators booted before Core Audio last restarted: no sound, and no simulated
    /// microphone, until they restart.
    public let simulatorsWithoutSound: [Simulator]

    public init(status: Status, openSimulators: [Simulator] = [], simulatorsWithoutSound: [Simulator] = []) {
        self.status = status
        self.openSimulators = openSimulators
        self.simulatorsWithoutSound = simulatorsWithoutSound
    }
}

public enum MicrophoneDriverAction: String, Codable, Equatable, Sendable {
    case install
    case remove
}

public struct MicrophoneState: Codable, Equatable, Sendable {
    public let deviceID: String
    public let supportedSources: [String]
    public let unsupportedReason: String?
    public let source: String
    public let applicationID: String?
    public let injecting: Bool
    /// Successfully finished recordings in the current app process, when observed.
    public let completedRecordings: Int64?
    public let pending: Bool
    public let permission: String
    public let history: [MicrophoneEvent]
    /// Measured audio level in 0...1, or nil when no measurement is available.
    public let level: Double?
    /// The source the device plays, with its fields; nil when off.
    public let selection: MicrophoneSelection?
    /// Seconds of audio a file or speech source plays at each recording, its first silence included.
    public let audioDuration: Double?
    /// The Mac's inputs a host source can play, when the device offers it.
    public let inputs: [MicrophoneInput]
    /// The input the Mac uses by default.
    public let defaultInput: String?

    public init(
        deviceID: String,
        supportedSources: [String],
        unsupportedReason: String? = nil,
        source: String,
        applicationID: String? = nil,
        injecting: Bool,
        completedRecordings: Int64? = nil,
        pending: Bool,
        permission: String,
        history: [MicrophoneEvent],
        level: Double? = nil,
        selection: MicrophoneSelection? = nil,
        audioDuration: Double? = nil,
        inputs: [MicrophoneInput] = [],
        defaultInput: String? = nil
    ) {
        self.deviceID = deviceID
        self.supportedSources = supportedSources
        self.unsupportedReason = unsupportedReason
        self.source = source
        self.applicationID = applicationID
        self.injecting = injecting
        self.completedRecordings = completedRecordings
        self.pending = pending
        self.permission = permission
        self.history = history
        self.level = level
        self.selection = selection
        self.audioDuration = audioDuration
        self.inputs = inputs
        self.defaultInput = defaultInput
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case supportedSources, unsupportedReason, source, injecting, pending, permission, history, level
        case selection, audioDuration, inputs, defaultInput, completedRecordings
        case applicationID = "applicationId"
    }
}

public struct MicrophoneEvent: Codable, Equatable, Sendable {
    public let source: String
    public let kind: String
    /// Seconds since the Unix epoch.
    public let timestamp: Double
    /// Elapsed seconds for a completed injection.
    public let duration: Double?
    public let text: String?
    public let fileName: String?

    public init(
        source: String,
        kind: String,
        timestamp: Double,
        duration: Double? = nil,
        text: String? = nil,
        fileName: String? = nil
    ) {
        self.source = source
        self.kind = kind
        self.timestamp = timestamp
        self.duration = duration
        self.text = text
        self.fileName = fileName
    }
}
