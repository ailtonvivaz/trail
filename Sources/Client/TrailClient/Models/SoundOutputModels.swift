/// Where a simulator or emulator plays its sound on the Mac, and what is true now.
public struct SoundOutputState: Codable, Hashable, Sendable {
    public struct Output: Codable, Hashable, Sendable, Identifiable {
        public let id: String
        public let name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    /// Plays on the Mac's output, silent while an agent uses the device.
    public static let automatic = "automatic"
    /// Always plays on the Mac's current output.
    public static let system = "system"
    /// Asks for silence, whoever uses the device. The state says it as `muted`.
    public static let none = "none"

    public let deviceID: String
    /// Why the output cannot change: `physicalDevice`, `startedOutsideTrail` or `unavailable`.
    public let unsupportedReason: String?
    /// Silence needs Trail's audio driver, which is missing or out of date.
    public let needsDriver: Bool
    /// `automatic`, `system` or an output's ID, which `outputs` lists while it is connected.
    public let output: String
    /// The chosen output's name, also while it is not connected; nil for `automatic` and `system`.
    public let outputName: String?
    /// The chosen output can play. Without it the device plays on the Mac's current one.
    public let outputAvailable: Bool
    /// The person turned the sound off.
    public let muted: Bool
    /// Why nobody hears the device now: `person` or `agent`; nil when it is heard.
    public let silence: String?
    public let agentUsing: Bool
    /// The agent that stopped less than two minutes ago and still counts as using the device.
    public let recentAgent: String?
    public let played: Bool
    /// The quick mute has something to offer now.
    public let showsControl: Bool
    public let level: Double?
    public let outputs: [Output]
    public let defaultOutput: String?

    public init(
        deviceID: String, unsupportedReason: String? = nil, needsDriver: Bool = false,
        output: String = Self.automatic, outputName: String? = nil, outputAvailable: Bool = true, muted: Bool = false, silence: String? = nil, agentUsing: Bool = false,
        recentAgent: String? = nil, played: Bool = false, showsControl: Bool = false, level: Double? = nil, outputs: [Output] = [],
        defaultOutput: String? = nil
    ) {
        self.deviceID = deviceID
        self.unsupportedReason = unsupportedReason
        self.needsDriver = needsDriver
        self.output = output
        self.outputName = outputName
        self.outputAvailable = outputAvailable
        self.muted = muted
        self.silence = silence
        self.agentUsing = agentUsing
        self.recentAgent = recentAgent
        self.played = played
        self.showsControl = showsControl
        self.level = level
        self.outputs = outputs
        self.defaultOutput = defaultOutput
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case unsupportedReason, needsDriver, output, outputName, outputAvailable, muted, silence, agentUsing, recentAgent, played
        case showsControl, level, outputs, defaultOutput
    }

    /// What the chosen output is called, connected or not.
    public var chosenName: String { outputs.first { $0.id == output }?.name ?? outputName ?? output }
}

/// One change of a device's sound output.
public enum SoundOutputChange: Hashable, Sendable {
    /// `automatic`, `system`, `none` or the ID of one of the Mac's outputs. The person's choice: an agent cannot make it.
    case output(String)
    /// While an agent uses the device on the automatic output, lasts until it finishes.
    case muted(Bool)
}
