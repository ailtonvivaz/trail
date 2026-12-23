import Foundation
import TrailRuntime

/// One of the Mac's audio outputs.
public struct SoundOutputDevice: Codable, Sendable, Hashable {
    public let id: String
    public let name: String
    /// It can connect while another device, not this Mac, plays on it (Bluetooth). Nothing says so.
    public let isShared: Bool

    public init(id: String, name: String, isShared: Bool = false) {
        self.id = id
        self.name = name
        self.isShared = isShared
    }
}

/// What the person chose for one device. It outlives the daemon, and an agent never changes it.
public struct SoundOutputPreference: Codable, Sendable, Hashable {
    /// Asks for silence until an output is chosen or the sound is turned on again.
    public static let none = "none"
    /// Plays on the Mac's current output.
    public static let system = "system"

    /// `system` or the ID of one of the Mac's outputs. nil until the person chooses: Trail leaves the
    /// device's own route as it is.
    public var output: String?
    /// What the chosen output is called, to name it while it is away. nil when `output` names none.
    public var outputName: String?
    /// The person turned the sound off. `output` is what turning it back on returns to.
    public var muted: Bool
    /// Silent while an agent uses the device, whatever the output.
    public var muteForAgents: Bool

    public init(output: String? = nil, outputName: String? = nil, muted: Bool = false, muteForAgents: Bool = true) {
        self.output = output
        self.outputName = outputName
        self.muted = muted
        self.muteForAgents = muteForAgents
    }

    /// The Mac output it names, nil when it follows the Mac's own.
    public var fixedOutput: String? {
        output == Self.system ? nil : output
    }
}

/// Where a device's sound goes on the Mac.
public enum SoundOutputDestination: Sendable, Hashable {
    /// Where it went before Trail changed anything.
    case original
    case system
    case device(id: String)
    /// Nobody hears it; recordings still do.
    case silent
}

/// A route Trail replaced on a device. The device can keep a route longer than the daemon lives, so it
/// is saved: only what Trail selected is ever undone.
public struct SoundOutputRoute: Codable, Sendable, Hashable {
    public let original: String
    public let selected: String

    public init(original: String, selected: String) {
        self.original = original
        self.selected = selected
    }
}

/// What a device plays, as its provider hears it.
public struct SoundOutputActivity: Sendable, Hashable {
    /// 0...1, the peak of the last moment. nil when this route cannot be measured.
    public let level: Double?
    /// Seconds since the last audible sample (or since the device last played, when it cannot be
    /// measured). nil when it played nothing.
    public let heardAgo: Double?

    public init(level: Double? = nil, heardAgo: Double? = nil) {
        self.level = level
        self.heardAgo = heardAgo
    }
}

/// What a provider can do with a device's sound now.
public struct SoundOutputSupport: Sendable, Hashable {
    public enum Unsupported: String, Sendable {
        case physicalDevice
        /// An emulator another tool started plays its own sound.
        case startedOutsideTrail
        case unavailable
    }

    public let unsupported: Unsupported?
    /// Silence needs Trail's audio driver, which is missing or out of date.
    public let needsDriver: Bool

    public init(unsupported: Unsupported? = nil, needsDriver: Bool = false) {
        self.unsupported = unsupported
        self.needsDriver = needsDriver
    }
}

/// A device's sound output: the choice, and what is true now.
public struct SoundOutputState: Sendable, Hashable {
    public let deviceID: DeviceID
    public let support: SoundOutputSupport
    public let preference: SoundOutputPreference
    /// The chosen output can play. Without it the device plays on the Mac's current one.
    public let outputAvailable: Bool
    /// Why nobody hears the device now; nil when it is heard.
    public let silence: SoundOutputPolicy.Silence?
    /// An agent is using the device, or stopped too recently to give the sound back.
    public let agentUsing: Bool
    /// The agent that stopped a moment ago and whose silence still lasts; nil while it works.
    public let recentAgent: String?
    /// The device made a sound in the current use.
    public let played: Bool
    /// The quick mute has something to offer (`SoundOutputPolicy`).
    public let showsControl: Bool
    public let level: Double?
    public let outputs: [SoundOutputDevice]
    public let defaultOutput: String?

    public init(
        deviceID: DeviceID, support: SoundOutputSupport, preference: SoundOutputPreference,
        outputAvailable: Bool, silence: SoundOutputPolicy.Silence?, agentUsing: Bool, recentAgent: String?, played: Bool, showsControl: Bool,
        level: Double?, outputs: [SoundOutputDevice], defaultOutput: String?
    ) {
        self.deviceID = deviceID
        self.support = support
        self.preference = preference
        self.outputAvailable = outputAvailable
        self.silence = silence
        self.agentUsing = agentUsing
        self.recentAgent = recentAgent
        self.played = played
        self.showsControl = showsControl
        self.level = level
        self.outputs = outputs
        self.defaultOutput = defaultOutput
    }
}

/// Who asks for a change. An agent's lasts while it uses the device and never touches the person's choice.
public enum SoundOutputRequester: Sendable, Hashable {
    case person
    case agent
}
