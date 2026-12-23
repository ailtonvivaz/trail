/// The one place that decides whether a device is heard on the Mac and whether the quick mute shows.
/// Every client shows the result.
public struct SoundOutputPolicy: Sendable, Hashable {
    public enum Silence: String, Sendable {
        /// The person turned the sound off.
        case person
        /// It stays silent while an agent uses the device.
        case agent
    }

    public var preference: SoundOutputPreference
    /// The chosen output can play. True when the choice names none. Without it the device plays on the Mac's current one.
    public var outputAvailable = true
    public var agentUsing = false
    /// Someone turned the sound on for the rest of this agent's use.
    public var unmutedForAgent = false
    public var canSilence = true
    public var played = false

    public init(preference: SoundOutputPreference = .init()) {
        self.preference = preference
    }

    public var silence: Silence? {
        guard canSilence else { return nil }
        if preference.muted { return .person }
        if preference.muteForAgents, agentUsing, !unmutedForAgent { return .agent }
        return nil
    }

    public var destination: SoundOutputDestination {
        if silence != nil { return .silent }
        if preference.output == nil { return .original }
        guard let output = preference.fixedOutput, outputAvailable else { return .system }
        return .device(id: output)
    }

    /// Only once the device made a sound: most apps never do. Then while there is something to decide:
    /// nobody hears it, or an agent's sound is heard and the person may want it off.
    public var showsControl: Bool {
        guard played else { return false }
        return silence != nil || (preference.muteForAgents && agentUsing)
    }

    /// Muting and unmuting apply to the agent's use, not to the person's choice.
    public var changesOnlyAgentUse: Bool { preference.muteForAgents && agentUsing && !preference.muted }
}
