import Foundation
import TrailLogging
import TrailRuntime

/// A platform's way of routing and measuring a device's sound.
public protocol SoundOutputProvider: Sendable {
    func support(for deviceID: DeviceID) async -> SoundOutputSupport
    /// Sends the device's sound to `destination`. `route` is what Trail had replaced on this device, if
    /// anything; returns what it has replaced now, nil when nothing of Trail's is left on the device.
    func apply(
        _ destination: SoundOutputDestination, route: SoundOutputRoute?, deviceID: DeviceID
    ) async throws -> SoundOutputRoute?
    /// What the device plays: the current reading at once, then the next ones until the stream is dropped.
    func activity(deviceID: DeviceID) -> AsyncStream<SoundOutputActivity>
    /// The device stopped: nothing of it is left to play.
    func stopped(deviceID: DeviceID) async
}

/// The Mac's audio outputs, without Trail's own.
public struct HostSoundOutputs: Sendable {
    public let outputs: @Sendable () -> [SoundOutputDevice]
    public let defaultOutput: @Sendable () -> String?
    /// Signals each change of either.
    public let changes: @Sendable () -> AsyncStream<Void>
    /// Takes a shared output for this Mac from whatever device plays on it. A simulator that starts to
    /// play there does not, and nobody hears it.
    public let claim: @Sendable (String) -> Void

    public init(
        outputs: @escaping @Sendable () -> [SoundOutputDevice] = { [] },
        defaultOutput: @escaping @Sendable () -> String? = { nil },
        changes: @escaping @Sendable () -> AsyncStream<Void> = { AsyncStream { $0.finish() } },
        claim: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.outputs = outputs
        self.defaultOutput = defaultOutput
        self.changes = changes
        self.claim = claim
    }
}

/// What the controller keeps on disk for a device.
public struct SavedSoundOutput: Codable, Sendable, Equatable {
    public var preference: SoundOutputPreference
    public var route: SoundOutputRoute?

    public init(preference: SoundOutputPreference = .init(), route: SoundOutputRoute? = nil) {
        self.preference = preference
        self.route = route
    }
}

public protocol SoundOutputStore: Sendable {
    func load() throws -> [String: SavedSoundOutput]
    func save(_ outputs: [String: SavedSoundOutput]) throws
}

/// Owns every device's sound output: follows who uses the device, asks `SoundOutputPolicy` and applies
/// the result, the newest one last.
public actor SoundOutputController {
    /// An agent that stopped sending commands may only be thinking. Its silence outlasts its control of
    /// the device by this much, so the sound does not come and go during one task.
    public static let agentLinger: Duration = .seconds(120)

    private struct Device {
        var saved = SavedSoundOutput()
        var started = false
        var agent: String?
        var agentName: String?
        var linger: Task<Void, Never>?
        var unmutedForAgent = false
        var played = false
        /// Sounds from before this moment belong to an earlier use.
        var windowStart: UInt64 = 0
        var level: Double?
        var support: SoundOutputSupport?
        var applied: SoundOutputDestination?
        var observers: [UUID: AsyncStream<SoundOutputState>.Continuation] = [:]
        var listening: Task<Void, Never>?
    }

    private static let logger = TrailLogger(.tools, "sound-output")
    private let provider: any SoundOutputProvider
    private let host: HostSoundOutputs
    private let store: any SoundOutputStore
    private let clock: any RuntimeClock
    private var devices: [DeviceID: Device] = [:]
    private var stored: [String: SavedSoundOutput]
    private var applying: [DeviceID: Task<Void, any Error>] = [:]
    private var closed = false
    private var connected: Set<String>
    /// Shared outputs the person has not chosen since they connected or the daemon started: sound sent
    /// there may go nowhere, unless the Mac itself plays on them.
    private var unproven: Set<String>

    public init(
        provider: any SoundOutputProvider,
        host: HostSoundOutputs,
        store: any SoundOutputStore,
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) {
        self.provider = provider
        self.host = host
        self.store = store
        self.clock = clock
        let outputs = host.outputs()
        connected = Set(outputs.map(\.id))
        unproven = Set(outputs.filter(\.isShared).map(\.id))
        do {
            stored = try store.load()
        } catch {
            Self.logger.error("Could not read the saved sound outputs", ["error.type": .type(of: error)])
            stored = [:]
        }
    }

    // MARK: Reading

    public func state(deviceID: DeviceID) async -> SoundOutputState {
        await refreshSupport(deviceID)
        if devices[deviceID]?.listening == nil, devices[deviceID]?.started == true {
            var readings = provider.activity(deviceID: deviceID).makeAsyncIterator()
            if let reading = await readings.next() { hear(reading, deviceID) }
        }
        return snapshot(deviceID)
    }

    /// The state now, then every change. The device is listened to only while someone subscribes.
    public func changes(deviceID: DeviceID) async -> AsyncStream<SoundOutputState> {
        let (stream, continuation) = AsyncStream<SoundOutputState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        await refreshSupport(deviceID)
        continuation.yield(snapshot(deviceID))
        guard !closed else {
            continuation.finish()
            return stream
        }
        let id = UUID()
        update(deviceID) { $0.observers[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id, deviceID) }
        }
        listen(deviceID)
        return stream
    }

    private func removeObserver(_ id: UUID, _ deviceID: DeviceID) {
        devices[deviceID]?.observers[id] = nil
        if devices[deviceID]?.observers.isEmpty == true { stopListening(deviceID) }
    }

    // MARK: Changing

    /// `system`, `none` or one of the Mac's outputs. Choosing any but `none` turns the sound on.
    @discardableResult
    public func setOutput(_ output: String, deviceID: DeviceID) async throws -> SoundOutputState {
        let support = try await requireSupport(deviceID)
        if output == SoundOutputPreference.none {
            try requireDriver(support)
            // The output stays, for when the sound is turned on again.
            try await change(deviceID) { Self.turnOff(&$0, at: clock.now()) }
            return await state(deviceID: deviceID)
        }
        let name = host.outputs().first { $0.id == output }?.name
        if output != SoundOutputPreference.system, name == nil {
            throw TrailError(
                code: .invalidArgument,
                message: "The Mac has no such sound output. List them with `trail sound status`.",
                details: [.init(key: "field", value: "output")]
            )
        }
        // The person picked it now, so they expect it to play.
        unproven.remove(output)
        try await change(deviceID) {
            $0.saved.preference.output = output
            $0.saved.preference.outputName = name
            $0.saved.preference.muted = false
        }
        claimOutput(deviceID)
        return await state(deviceID: deviceID)
    }

    @discardableResult
    public func setMuted(
        _ muted: Bool, by requester: SoundOutputRequester, deviceID: DeviceID
    ) async throws -> SoundOutputState {
        let support = try await requireSupport(deviceID)
        if muted { try requireDriver(support) }
        let policy = policy(deviceID)
        if requester == .agent, !policy.changesOnlyAgentUse {
            // Already what the agent wants: nothing to refuse.
            // An agent that is not using the device yet has nothing to change either.
            guard (policy.silence != nil) != muted, preferenceIsChosen(deviceID) else { return await state(deviceID: deviceID) }
            throw TrailError(
                code: .forbidden,
                message: muted
                    ? "The person chose to always hear this device."
                    : "The person turned this device's sound off.",
                details: [
                    .init(key: "reason", value: "chosen_by_person"),
                    .init(key: "remediation", value: "Leave the sound as it is. Only the person changes this choice, in Trail Desktop or with `trail sound`."),
                ]
            )
        }
        try await change(deviceID) {
            if muted, !policy.changesOnlyAgentUse { return Self.turnOff(&$0, at: clock.now()) }
            if !policy.changesOnlyAgentUse { $0.saved.preference.muted = false }
            // Turning it on during an agent's use is asking to hear that agent.
            $0.unmutedForAgent = !muted
        }
        if !muted, requester == .person { claimOutput(deviceID) }
        return await state(deviceID: deviceID)
    }

    /// Only when the person asks to hear a device: headphones another device plays on are taken from it.
    private func claimOutput(_ deviceID: DeviceID) {
        let output: String? = switch policy(deviceID).destination {
        case .silent: nil
        case .original, .system: host.defaultOutput()
        case let .device(id): id
        }
        guard let output, host.outputs().contains(where: { $0.id == output && $0.isShared }) else { return }
        host.claim(output)
    }

    private static func turnOff(_ device: inout Device, at now: UInt64) {
        device.saved.preference.muted = true
        device.unmutedForAgent = false
        device.played = false
        device.windowStart = now
    }

    private func requireDriver(_ support: SoundOutputSupport) throws {
        guard support.needsDriver else { return }
        throw TrailError(
            code: .capabilityUnavailable,
            message: "Silencing a simulator needs Trail's audio driver on this Mac.",
            details: [
                .init(key: "reason", value: "audio_driver_required"),
                .init(key: "remediation", value: "Ask the person to install it in Trail Desktop, Settings > Platforms, or with `trail microphone driver install`; macOS asks for an administrator password."),
            ]
        )
    }

    /// Whether the device is silent while an agent uses it. The person's choice, whatever the output.
    @discardableResult
    public func setMuteForAgents(_ mute: Bool, deviceID: DeviceID) async throws -> SoundOutputState {
        let support = try await requireSupport(deviceID)
        if mute { try requireDriver(support) }
        try await change(deviceID) {
            $0.saved.preference.muteForAgents = mute
            $0.unmutedForAgent = false
        }
        if !mute, policy(deviceID).agentUsing { claimOutput(deviceID) }
        return await state(deviceID: deviceID)
    }

    private func preferenceIsChosen(_ deviceID: DeviceID) -> Bool {
        let preference = devices[deviceID]?.saved.preference ?? .init()
        return preference.muted || !preference.muteForAgents
    }

    // MARK: What happens around it

    /// The agent that controls the device now and what the person knows it by, nil when none does.
    public func agentChanged(_ agent: String?, name: String? = nil, deviceID: DeviceID) async {
        guard !closed else { return }
        if let agent {
            var isNew = false
            let wasLingering = devices[deviceID]?.linger != nil
            update(deviceID) {
                $0.linger?.cancel()
                $0.linger = nil
                $0.agentName = name
                isNew = $0.agent != agent
                guard isNew else { return }
                $0.agent = agent
                $0.unmutedForAgent = false
                $0.played = false
                $0.windowStart = clock.now()
            }
            if isNew { await settle(deviceID) } else if wasLingering { publish(deviceID) }
        } else if let device = devices[deviceID], device.agent != nil, device.linger == nil {
            let clock = clock
            let wait = Task { [weak self] in
                do {
                    try await clock.sleep(for: Self.agentLinger)
                } catch {
                    return // The agent came back, the person took over or the device stopped.
                }
                await self?.agentFinished(deviceID: deviceID)
            }
            update(deviceID) { $0.linger = wait }
            publish(deviceID)
        }
    }

    /// The agent is done for good: the person took the device over, or its silence ran out.
    public func agentFinished(deviceID: DeviceID) async {
        guard devices[deviceID]?.agent != nil else { return }
        update(deviceID) { Self.endAgent(&$0, at: clock.now()) }
        await settle(deviceID)
    }

    private static func endAgent(_ device: inout Device, at now: UInt64) {
        device.linger?.cancel()
        device.linger = nil
        device.agent = nil
        device.agentName = nil
        device.unmutedForAgent = false
        device.played = false
        device.windowStart = now
    }

    /// The devices that are on now.
    public func devicesObserved(started: Set<DeviceID>) async {
        guard !closed else { return }
        for deviceID in devices.keys where devices[deviceID]?.started == true && !started.contains(deviceID) {
            update(deviceID) {
                Self.endAgent(&$0, at: clock.now())
                $0.started = false
                $0.applied = nil
                $0.level = nil
            }
            stopListening(deviceID)
            await provider.stopped(deviceID: deviceID)
            await refreshSupport(deviceID)
            publish(deviceID)
        }
        for deviceID in started where deviceID.namespace.environment != .physical && devices[deviceID]?.started != true {
            update(deviceID) { $0.started = true }
            await settle(deviceID)
            if devices[deviceID]?.observers.isEmpty == false { listen(deviceID) }
        }
    }

    /// The driver or the Mac's outputs changed: what each device can do, and where it plays, may have too.
    public func hostChanged() async {
        guard !closed else { return }
        let outputs = host.outputs()
        unproven.formUnion(outputs.filter { $0.isShared && !connected.contains($0.id) }.map(\.id))
        connected = Set(outputs.map(\.id))
        unproven.formIntersection(connected)
        for deviceID in Array(devices.keys) {
            devices[deviceID]?.applied = nil
            await settle(deviceID)
        }
    }

    /// Follows the Mac's outputs until the stream ends.
    public func followHost() async {
        for await _ in host.changes() { await hostChanged() }
    }

    /// Gives every device that is silent only for an agent its sound back: nobody will do it later.
    public func shutdown() async {
        guard !closed else { return }
        for deviceID in Array(devices.keys) {
            await agentFinished(deviceID: deviceID)
            stopListening(deviceID)
            devices[deviceID]?.observers.values.forEach { $0.finish() }
            devices[deviceID]?.observers = [:]
        }
        closed = true
    }

    // MARK: Applying

    private func policy(_ deviceID: DeviceID) -> SoundOutputPolicy {
        let device = devices[deviceID] ?? Device(saved: stored[deviceID.rawValue] ?? .init())
        var policy = SoundOutputPolicy(preference: device.saved.preference)
        if let fixed = device.saved.preference.fixedOutput {
            policy.outputAvailable = host.outputs().contains { $0.id == fixed }
                && (!unproven.contains(fixed) || host.defaultOutput() == fixed)
        }
        policy.agentUsing = device.agent != nil
        policy.unmutedForAgent = device.unmutedForAgent
        policy.canSilence = device.support.map { $0.unsupported == nil && !$0.needsDriver } ?? false
        policy.played = device.played
        return policy
    }

    /// Changes a device and applies it; a change that could not be applied is undone.
    private func change(_ deviceID: DeviceID, _ body: (inout Device) -> Void) async throws {
        let before = devices[deviceID]
        update(deviceID, body)
        do {
            try await apply(deviceID)
        } catch {
            update(deviceID) {
                $0.saved.preference = before?.saved.preference ?? .init()
                $0.unmutedForAgent = before?.unmutedForAgent ?? false
            }
            publish(deviceID)
            throw error
        }
        persist(deviceID)
        publish(deviceID)
    }

    /// Applies what the policy says now. A failure leaves the device as it is until the next change.
    private func settle(_ deviceID: DeviceID) async {
        await refreshSupport(deviceID)
        do {
            try await apply(deviceID)
        } catch {
            Self.logger.debug("Could not route a device's sound", ["error.type": .type(of: error)])
        }
        publish(deviceID)
    }

    /// One change at a time per device; each one applies what is wanted when its turn comes.
    private func apply(_ deviceID: DeviceID) async throws {
        let previous = applying[deviceID]
        let task = Task { [weak self] in
            _ = await previous?.result
            try await self?.applyNow(deviceID)
        }
        applying[deviceID] = task
        defer { if applying[deviceID] == task { applying[deviceID] = nil } }
        try await task.value
    }

    private func applyNow(_ deviceID: DeviceID) async throws {
        guard let device = devices[deviceID], device.started, device.support?.unsupported == nil else { return }
        let wanted = policy(deviceID).destination
        guard device.applied != wanted else { return }
        let route = try await provider.apply(wanted, route: device.saved.route, deviceID: deviceID)
        update(deviceID) {
            $0.applied = $0.started ? wanted : nil
            $0.saved.route = route
        }
        if route != device.saved.route { persist(deviceID) }
    }

    @discardableResult
    private func requireSupport(_ deviceID: DeviceID) async throws -> SoundOutputSupport {
        let support = await refreshSupport(deviceID)
        guard let unsupported = support.unsupported else { return support }
        let message = switch unsupported {
        case .physicalDevice: "A physical device plays on its own speaker."
        case .startedOutsideTrail: "Another tool started this emulator, so its sound cannot be changed. Restart it with Trail."
        case .unavailable: "This device's sound output cannot be changed on this Mac."
        }
        throw TrailError(
            code: .capabilityUnavailable, message: message,
            details: [.init(key: "reason", value: unsupported.rawValue)]
        )
    }

    @discardableResult
    private func refreshSupport(_ deviceID: DeviceID) async -> SoundOutputSupport {
        let support = deviceID.namespace.environment == .physical
            ? SoundOutputSupport(unsupported: .physicalDevice)
            : await provider.support(for: deviceID)
        update(deviceID) { $0.support = support }
        return support
    }

    // MARK: Listening

    private func listen(_ deviceID: DeviceID) {
        guard !closed, let device = devices[deviceID], device.started, device.listening == nil,
              device.support?.unsupported == nil else { return }
        let readings = provider.activity(deviceID: deviceID)
        update(deviceID) {
            $0.listening = Task { [weak self] in
                for await reading in readings {
                    guard !Task.isCancelled else { return }
                    await self?.heard(reading, deviceID)
                }
            }
        }
    }

    private func stopListening(_ deviceID: DeviceID) {
        devices[deviceID]?.listening?.cancel()
        devices[deviceID]?.listening = nil
        devices[deviceID]?.level = nil
    }

    private func heard(_ reading: SoundOutputActivity, _ deviceID: DeviceID) {
        let before = snapshot(deviceID)
        hear(reading, deviceID)
        if snapshot(deviceID) != before { publish(deviceID) }
    }

    private func hear(_ reading: SoundOutputActivity, _ deviceID: DeviceID) {
        let now = clock.now()
        update(deviceID) {
            $0.level = reading.level
            guard let ago = reading.heardAgo else { return }
            let since = UInt64(max(0, ago) * 1_000_000_000)
            if now > since, now - since >= $0.windowStart { $0.played = true }
        }
    }

    // MARK: State

    private func update(_ deviceID: DeviceID, _ body: (inout Device) -> Void) {
        var device = devices[deviceID] ?? Device(saved: stored[deviceID.rawValue] ?? .init())
        body(&device)
        devices[deviceID] = device
    }

    private func snapshot(_ deviceID: DeviceID) -> SoundOutputState {
        let device = devices[deviceID] ?? Device(saved: stored[deviceID.rawValue] ?? .init())
        let policy = policy(deviceID)
        return SoundOutputState(
            deviceID: deviceID,
            support: device.support ?? .init(unsupported: .unavailable),
            preference: device.saved.preference,
            outputAvailable: policy.outputAvailable,
            silence: policy.silence,
            agentUsing: policy.agentUsing,
            recentAgent: device.linger == nil ? nil : device.agentName,
            played: device.played,
            showsControl: policy.showsControl,
            level: device.level,
            outputs: host.outputs(),
            defaultOutput: host.defaultOutput()
        )
    }

    private func publish(_ deviceID: DeviceID) {
        guard let observers = devices[deviceID]?.observers, !observers.isEmpty else { return }
        let state = snapshot(deviceID)
        for observer in observers.values { observer.yield(state) }
    }

    private func persist(_ deviceID: DeviceID) {
        let saved = devices[deviceID]?.saved ?? .init()
        stored[deviceID.rawValue] = saved == .init() ? nil : saved
        do {
            try store.save(stored)
        } catch {
            Self.logger.error("Could not save a device's sound output", ["error.type": .type(of: error)])
        }
    }
}
