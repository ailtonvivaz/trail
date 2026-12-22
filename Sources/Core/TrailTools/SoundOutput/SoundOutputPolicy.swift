/// The one place that decides whether a device is heard on the Mac and whether the quick mute shows.
/// Every client shows the result.
public struct SoundOutputPolicy: Sendable, Hashable {
    public enum Silence: String, Sendable {
        /// The person turned the sound off.
        case person
        /// Automatic keeps it silent while an agent uses the device.
        case agent
        /// The chosen output is not connected: the sound does not move to another one by itself.
        case outputMissing
    }

    public var preference: SoundOutputPreference
    /// The chosen output is connected. True when the choice names none.
    public var outputConnected = true
    public var agentUsing = false
    /// Someone turned the sound on for the rest of this agent's use.
    public var unmutedForAgent = false
    public var canSilence = true
    public var played = false

    public init(preference: SoundOutputPreference = .init()) {
        self.preference = preference
    }

    private var automatic: Bool { preference.output == SoundOutputPreference.automatic }

    public var silence: Silence? {
        guard canSilence else { return nil }
        if preference.muted { return .person }
        if automatic, agentUsing, !unmutedForAgent { return .agent }
        return outputConnected ? nil : .outputMissing
    }

    public var destination: SoundOutputDestination {
        if silence != nil { return .silent }
        if preference.output == SoundOutputPreference.system { return .system }
        if let output = preference.fixedOutput, outputConnected { return .device(id: output) }
        return .original
    }

    /// Only once the device made a sound: most apps never do. Then while there is something to decide:
    /// nobody hears it, or an agent's sound is heard and the person may want it off.
    public var showsControl: Bool {
        guard played else { return false }
        return silence != nil || (automatic && agentUsing)
    }

    /// Muting and unmuting apply to the agent's use, not to the person's choice.
    public var changesOnlyAgentUse: Bool { automatic && agentUsing && !preference.muted }
}
