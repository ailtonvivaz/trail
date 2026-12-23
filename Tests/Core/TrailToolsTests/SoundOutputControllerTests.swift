import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools

@Suite("Sound output policy")
struct SoundOutputPolicyTests {
    struct Example: Sendable, CustomTestStringConvertible {
        let testDescription: String
        var output: String?
        var muteForAgents = true
        var muted = false
        var connected = true
        var agent = false
        var unmuted = false
        var canSilence = true
        let destination: SoundOutputDestination
        var silence: SoundOutputPolicy.Silence?
        /// Whether the quick mute shows once the device played something.
        let control: Bool
    }

    @Test("Who uses the device and what the person chose decide where it plays", arguments: [
        Example(testDescription: "a person", destination: .original, control: false),
        Example(testDescription: "an agent", agent: true, destination: .silent, silence: .agent, control: true),
        Example(testDescription: "an agent someone wants to hear", agent: true, unmuted: true, destination: .original, control: true),
        Example(testDescription: "an agent, no driver", agent: true, canSilence: false, destination: .original, control: true),
        Example(testDescription: "an agent the person wants to hear", muteForAgents: false, agent: true, destination: .original, control: false),
        Example(testDescription: "an agent, an output chosen", output: "usb", agent: true, destination: .silent, silence: .agent, control: true),
        Example(testDescription: "an output chosen", output: "usb", destination: .device(id: "usb"), control: false),
        Example(testDescription: "the Mac's output chosen", output: "system", destination: .system, control: false),
        Example(testDescription: "a chosen output unplugged", output: "usb", connected: false, destination: .system, control: false),
        Example(testDescription: "a chosen output unplugged, an agent the person wants to hear", output: "usb", muteForAgents: false, connected: false, agent: true, destination: .system, control: false),
        Example(testDescription: "sound turned off", muted: true, destination: .silent, silence: .person, control: true),
        Example(testDescription: "sound turned off, an agent", muted: true, agent: true, unmuted: true, destination: .silent, silence: .person, control: true),
    ])
    func decides(_ example: Example) {
        var policy = SoundOutputPolicy(preference: .init(
            output: example.output, muted: example.muted, muteForAgents: example.muteForAgents
        ))
        policy.outputAvailable = example.connected
        policy.agentUsing = example.agent
        policy.unmutedForAgent = example.unmuted
        policy.canSilence = example.canSilence
        #expect(policy.destination == example.destination)
        #expect(policy.silence == example.silence)
        #expect(!policy.showsControl, "Nothing played yet")
        policy.played = true
        #expect(policy.showsControl == example.control)
    }
}

@Suite("Sound output controller", .timeLimit(.minutes(1)))
struct SoundOutputControllerTests {
    private let device: DeviceID
    private let provider = FakeSoundOutputProvider()
    private let store = MemorySoundOutputStore()
    private let clock = FakeRuntimeClock()
    private let controller: SoundOutputController

    init() throws {
        device = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "simulation")
        clock.advance(by: 1_000_000_000_000)
        controller = SoundOutputController(
            provider: provider,
            host: HostSoundOutputs(outputs: { [.init(id: "usb", name: "USB")] }, defaultOutput: { "speakers" }),
            store: store, clock: clock
        )
    }

    @Test("Silent while an agent uses the device; the sound returns only after the agent stayed away")
    func agentUse() async throws {
        await controller.devicesObserved(started: [device])
        await controller.agentChanged("a", name: "Agent", deviceID: device)
        #expect(await controller.state(deviceID: device).silence == .agent)
        #expect(await controller.state(deviceID: device).recentAgent == nil)

        await controller.agentChanged(nil, deviceID: device)
        #expect(await controller.state(deviceID: device).recentAgent == "Agent")
        let deadline = clock.now() + 120_000_000_000
        await clock.waitForSleep(untilMonotonicNanoseconds: deadline)
        #expect(provider.applied == [.original, .silent])

        var changes = await controller.changes(deviceID: device).makeAsyncIterator()
        #expect(await changes.next()?.silence == .agent)
        clock.advance(to: deadline)
        #expect(await changes.next()?.silence == nil)
        #expect(provider.applied == [.original, .silent, .original])
    }

    @Test("Simulators and emulators are routed, a physical device never", arguments: [
        (DeviceNamespace.iOSSimulator, true), (.androidEmulator, true), (.iOSDevice, false), (.androidDevice, false),
    ])
    func whichDevices(namespace: DeviceNamespace, isRouted: Bool) async throws {
        let device = try DeviceID(namespace: namespace, nativeIdentifier: "device")
        await controller.devicesObserved(started: [device])
        #expect(provider.applied == (isRouted ? [.original] : []))
    }

    @Test("Taking the device over returns the sound at once")
    func takeOver() async {
        await controller.devicesObserved(started: [device])
        await controller.agentChanged("a", deviceID: device)
        await controller.agentFinished(deviceID: device)
        #expect(provider.applied == [.original, .silent, .original])
    }

    @Test("Hearing an agent lasts for that agent and is not saved")
    func unmuteIsPerAgent() async throws {
        await controller.devicesObserved(started: [device])
        await controller.agentChanged("a", deviceID: device)
        #expect(try await controller.setMuted(false, by: .person, deviceID: device).silence == nil)
        await controller.agentChanged("b", deviceID: device)
        #expect(await controller.state(deviceID: device).silence == .agent)
        #expect(store.saved.withLock { $0 }.values.allSatisfy { $0.preference == .init() })
    }

    @Test("An agent never changes what the person chose", arguments: [
        (SoundOutputPreference(muteForAgents: false), true),
        (SoundOutputPreference(muted: true), false),
    ])
    func agentCannotOverride(preference: SoundOutputPreference, muted: Bool) async throws {
        await controller.devicesObserved(started: [device])
        try await controller.setMuteForAgents(preference.muteForAgents, deviceID: device)
        if preference.muted { try await controller.setMuted(true, by: .person, deviceID: device) }
        await controller.agentChanged("a", deviceID: device)
        let error = await #expect(throws: TrailError.self) {
            try await controller.setMuted(muted, by: .agent, deviceID: device)
        }
        #expect(error?.code == .forbidden)
        #expect(await controller.state(deviceID: device).preference == preference)
    }

    @Test("No sound chosen during an agent's use outlasts it and keeps the output")
    func noSound() async throws {
        await controller.devicesObserved(started: [device])
        try await controller.setOutput("usb", deviceID: device)
        await controller.agentChanged("a", deviceID: device)
        #expect(try await controller.setOutput("none", deviceID: device).silence == .person)
        await controller.agentFinished(deviceID: device)
        #expect(await controller.state(deviceID: device).preference == .init(output: "usb", outputName: "USB", muted: true))
        #expect(provider.applied.last == .silent)
    }

    @Test("A chosen output that comes back plays again; Bluetooth only while the Mac plays on it, or once chosen again", arguments: [false, true])
    func outputReturns(isShared: Bool) async throws {
        let chosen = SoundOutputDevice(id: "chosen", name: "Chosen", isShared: isShared)
        let outputs = Mutex([chosen]), current = Mutex("speakers")
        let controller = SoundOutputController(
            provider: provider,
            host: HostSoundOutputs(outputs: { outputs.withLock { $0 } }, defaultOutput: { current.withLock { $0 } }),
            store: store, clock: clock
        )
        await controller.devicesObserved(started: [device])
        try await controller.setOutput("chosen", deviceID: device)
        #expect(provider.applied == [.original, .device(id: "chosen")])

        outputs.withLock { $0 = [] }
        await controller.hostChanged()
        #expect(await controller.state(deviceID: device).outputAvailable == false)
        #expect(await controller.state(deviceID: device).preference.outputName == "Chosen")
        #expect(provider.applied.last == .system)

        outputs.withLock { $0 = [chosen] }
        await controller.hostChanged()
        #expect(provider.applied.last == (isShared ? .system : .device(id: "chosen")))

        current.withLock { $0 = "chosen" }
        await controller.hostChanged()
        #expect(provider.applied.last == .device(id: "chosen"))
        #expect(await controller.state(deviceID: device).outputAvailable)

        // macOS can make them its output for a moment and go back.
        current.withLock { $0 = "speakers" }
        await controller.hostChanged()
        #expect(provider.applied.last == (isShared ? .system : .device(id: "chosen")))

        try await controller.setOutput("chosen", deviceID: device)
        #expect(provider.applied.last == .device(id: "chosen"))
        #expect(await controller.state(deviceID: device).outputAvailable)
    }

    @Test("A saved Bluetooth output is not trusted at start unless the Mac plays on it", arguments: [
        (false, "speakers", true), (true, "speakers", false), (true, "chosen", true),
    ])
    func savedOutputAtStart(isShared: Bool, current: String, plays: Bool) async throws {
        try store.save([device.rawValue: .init(preference: .init(output: "chosen", outputName: "Chosen"))])
        let controller = SoundOutputController(
            provider: provider,
            host: HostSoundOutputs(
                outputs: { [.init(id: "chosen", name: "Chosen", isShared: isShared)] }, defaultOutput: { current }
            ),
            store: store, clock: clock
        )
        await controller.devicesObserved(started: [device])
        #expect(provider.applied == [plays ? .device(id: "chosen") : .system])
    }

    @Test("Another output keeps an agent silent, and hearing agents keeps the output")
    func independentChoices() async throws {
        await controller.devicesObserved(started: [device])
        await controller.agentChanged("a", deviceID: device)
        #expect(try await controller.setOutput("usb", deviceID: device).silence == .agent)
        #expect(try await controller.setMuteForAgents(false, deviceID: device).silence == nil)
        #expect(provider.applied.last == .device(id: "usb"))
        #expect(await controller.state(deviceID: device).preference == .init(output: "usb", outputName: "USB", muteForAgents: false))
    }

    @Test("Asking to hear a device takes Bluetooth headphones for the Mac; nothing else does", arguments: [
        (true, "chosen", ["chosen"]), (false, "chosen", []), (true, "system", ["chosen"]), (true, "none", []),
    ])
    func claims(isShared: Bool, output: String, claimed: [String]) async throws {
        let claims = Mutex([String]())
        let controller = SoundOutputController(
            provider: provider,
            host: HostSoundOutputs(
                outputs: { [.init(id: "chosen", name: "Chosen", isShared: isShared)] }, defaultOutput: { "chosen" },
                claim: { id in claims.withLock { $0.append(id) } }
            ),
            store: store, clock: clock
        )
        await controller.devicesObserved(started: [device])
        await controller.agentChanged("a", deviceID: device)
        try await controller.setMuted(false, by: .agent, deviceID: device)
        await controller.agentFinished(deviceID: device)
        await controller.hostChanged()
        #expect(claims.withLock { $0 } == [])

        try await controller.setOutput(output, deviceID: device)
        #expect(claims.withLock { $0 } == claimed)
    }

    @Test("Without the driver, silence is refused with what to do")
    func needsDriver() async throws {
        provider.support.withLock { $0 = .init(needsDriver: true) }
        await controller.devicesObserved(started: [device])
        let error = await #expect(throws: TrailError.self) {
            try await controller.setMuted(true, by: .person, deviceID: device)
        }
        #expect(error?.code == .capabilityUnavailable)
        #expect(error?.details.first == .init(key: "reason", value: "audio_driver_required"))
        #expect(await controller.state(deviceID: device).preference == .init())
    }

    @Test("A choice that could not be applied is undone")
    func failedChange() async throws {
        await controller.devicesObserved(started: [device])
        provider.failure.withLock { $0 = TrailError(code: .capabilityUnavailable, message: "No route.") }
        await #expect(throws: TrailError.self) { try await controller.setOutput("usb", deviceID: device) }
        #expect(await controller.state(deviceID: device).preference == .init())
        #expect(store.saved.withLock { $0 }.values.allSatisfy { $0.preference == .init() })
    }

    @Test("Only sound from the current use counts as played")
    func played() async throws {
        await controller.devicesObserved(started: [device])
        clock.advance(by: 10_000_000_000)
        await controller.agentChanged("a", deviceID: device)
        clock.advance(by: 1_000_000_000)
        provider.reading.withLock { $0 = .init(level: 0, heardAgo: 5) }
        #expect(await controller.state(deviceID: device).showsControl == false)
        provider.reading.withLock { $0 = .init(level: 0.4, heardAgo: 0) }
        #expect(await controller.state(deviceID: device).showsControl)
        await controller.agentChanged("b", deviceID: device)
        provider.reading.withLock { $0 = .init(level: 0, heardAgo: 1) }
        clock.advance(by: 500_000_000)
        #expect(await controller.state(deviceID: device).showsControl == false)
    }

    @Test("A route left by an earlier daemon is handed back to the provider when the device is seen")
    func recoversRoute() async throws {
        let route = SoundOutputRoute(original: "before", selected: "silent")
        store.saved.withLock { $0 = [device.rawValue: .init(route: route)] }
        let next = SoundOutputController(provider: provider, host: .init(), store: store, clock: clock)
        await next.devicesObserved(started: [device])
        #expect(provider.applied == [.original])
        #expect(provider.routes.withLock { $0 } == [route])
        #expect(store.saved.withLock { $0 } == [:])
    }

    @Test("Shutting down gives an agent's device its sound back")
    func shutdown() async {
        await controller.devicesObserved(started: [device])
        await controller.agentChanged("a", deviceID: device)
        await controller.shutdown()
        #expect(provider.applied.last == .original)
    }
}

private final class FakeSoundOutputProvider: SoundOutputProvider {
    let support = Mutex(SoundOutputSupport())
    let failure = Mutex<TrailError?>(nil)
    let reading = Mutex(SoundOutputActivity())
    let routes = Mutex<[SoundOutputRoute?]>([])
    private let destinations = Mutex<[SoundOutputDestination]>([])
    var applied: [SoundOutputDestination] { destinations.withLock { $0 } }

    func support(for deviceID: DeviceID) async -> SoundOutputSupport { support.withLock { $0 } }

    func apply(
        _ destination: SoundOutputDestination, route: SoundOutputRoute?, deviceID: DeviceID
    ) async throws -> SoundOutputRoute? {
        if let failure = failure.withLock({ $0 }) { throw failure }
        destinations.withLock { $0.append(destination) }
        routes.withLock { $0.append(route) }
        return destination == .original ? nil : SoundOutputRoute(original: "before", selected: "\(destination)")
    }

    func activity(deviceID: DeviceID) -> AsyncStream<SoundOutputActivity> {
        let reading = reading.withLock { $0 }
        return AsyncStream { $0.yield(reading) }
    }

    func stopped(deviceID: DeviceID) async {}
}

private final class MemorySoundOutputStore: SoundOutputStore {
    let saved = Mutex<[String: SavedSoundOutput]>([:])
    func load() throws -> [String: SavedSoundOutput] { saved.withLock { $0 } }
    func save(_ outputs: [String: SavedSoundOutput]) throws { saved.withLock { $0 = outputs } }
}
