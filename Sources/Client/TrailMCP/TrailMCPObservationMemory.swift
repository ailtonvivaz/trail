import TrailClient

/// The last observation this MCP server handed to the agent, per device and application
///. `wait_for_screen_change` (`mode: change`) waits for a
/// change from it, so the agent no longer carries `baseline`/`visualBaseline` between calls.
///
/// One instance per server (`TrailMCPToolCatalog.current` creates it and passes it to the tools
/// that observe); there is no global state. A stdio server serves one agent, so with parallel
/// reads the last one recorded wins, which is the screen the agent received last.
///
/// An observation is stored under the canonical device id of its reference and under the device
/// selector of the call that produced it (`@started`, a name or a short reference), because a
/// later wait may name the device either way.
actor TrailMCPObservationMemory {
    struct Observation: Equatable, Sendable {
        let semantic: ObservationReference
        let visual: VisualObservationReference?
    }

    private struct Key: Hashable {
        let device: String
        let application: String
    }

    private var observations: [Key: Observation] = [:]
    /// The application of the latest observation per device key, for a wait that names none.
    private var latestApplication: [String: String] = [:]

    /// Remembers `semantic` (and `visual`, when the observation carried one) as the last thing
    /// the agent saw. A newer semantic observation replaces the visual reference too: a reference
    /// from an older read would make a visual `change` fire on what the agent already saw.
    func record(
        semantic: ObservationReference,
        visual: VisualObservationReference?,
        deviceSelector: String?
    ) {
        let observation = Observation(semantic: semantic, visual: visual)
        var devices: Set<String> = [semantic.deviceID]
        if let deviceSelector, !deviceSelector.isEmpty { devices.insert(deviceSelector) }
        for device in devices {
            observations[Key(device: device, application: semantic.applicationID)] = observation
            latestApplication[device] = semantic.applicationID
        }
    }

    /// The last observation for `deviceID` (canonical id or the selector it was recorded under)
    /// and `applicationID`; without an application, the device's latest.
    func lastObservation(deviceID: String, applicationID: String?) -> Observation? {
        guard let application = applicationID ?? latestApplication[deviceID] else { return nil }
        return observations[Key(device: deviceID, application: application)]
    }
}

extension TrailMCPObservationMemory {
    func record(_ snapshot: PerceptionSnapshot, deviceSelector: String?) {
        record(semantic: snapshot.reference, visual: nil, deviceSelector: deviceSelector)
    }

    /// The screen a synchronization delivered (an action's wait or a wait), when it delivered one.
    func record(_ synchronization: SynchronizationResult, deviceSelector: String?) {
        guard let snapshot = synchronization.terminalSnapshot else { return }
        record(
            semantic: snapshot.reference,
            visual: synchronization.terminalVisualObservation,
            deviceSelector: deviceSelector
        )
    }
}
