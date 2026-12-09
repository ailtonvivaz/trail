import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop presentation state")
struct DesktopStateTests {
    @Test("Selection survives refresh when the device remains present")
    func preservesSelection() {
        let devices = [Self.device(id: "ios:one"), Self.device(id: "android:two")]
        #expect(DeviceSelectionPolicy.reconcile(currentID: "android:two", devices: devices) == "android:two")
    }

    @Test("With nothing chosen, the first started device in the list is selected")
    func selectsFirstStartedDevice() {
        let stopped = Self.device(id: "ios:zero", state: .stopped)
        let first = Self.device(id: "android:one", state: .started)
        let second = Self.device(id: "ios:two", state: .started)
        #expect(DeviceSelectionPolicy.reconcile(currentID: nil, devices: [stopped, first, second]) == first.id)
        #expect(DeviceSelectionPolicy.reconcile(currentID: nil, devices: [stopped]) == nil)
    }

    @Test("Stopped devices remain visible and selectable without claiming a session")
    func preservesStoppedSelection() {
        let stopped = Self.device(id: "ios:stopped", state: .stopped)
        let otherStopped = Self.device(id: "android:stopped", state: .stopped)

        #expect(DeviceSelectionPolicy.reconcile(
            currentID: stopped.id,
            devices: [stopped, otherStopped]
        ) == stopped.id)
        #expect(!stopped.isStarted)
    }

    @Test("A disconnected physical device is never picked on its own, but a chosen one stays")
    func neverPicksDisconnected() {
        let disconnected = Self.device(id: "ios:phone", state: .started, presence: .disconnected)
        let running = Self.device(id: "android:two", state: .started)
        #expect(DeviceSelectionPolicy.reconcile(currentID: nil, devices: [disconnected]) == nil)
        #expect(DeviceSelectionPolicy.reconcile(currentID: nil, devices: [disconnected, running]) == running.id)
        #expect(DeviceSelectionPolicy.reconcile(currentID: disconnected.id, devices: [disconnected, running]) == disconnected.id)
    }

    @Test("A free physical device ahead in the daemon's order never wins over a simulator that is on")
    func prefersDeviceThisTrailIsOn() {
        let phone = Self.device(id: "ios:phone", state: .started, presence: .connected)
        let simulator = Self.device(id: "ios:sim", state: .started)
        #expect(phone.listTier == 1)
        #expect(simulator.listTier == 0)
        #expect(DeviceSelectionPolicy.reconcile(currentID: nil, devices: [phone, simulator]) == simulator.id)
    }

    @Test("Launch arguments use whitespace boundaries")
    func launchArguments() {
        #expect(ApplicationController.parseArguments("--flag  value\nthird") == ["--flag", "value", "third"])
        #expect(ApplicationController.parseArguments("   ").isEmpty)
    }

    @MainActor
    @Test("Launch selection remains pending until discovery confirms the device")
    func launchSelectionIsAnIntent() {
        let state = DesktopAppState()
        state.applyLaunchDeviceSelection("android-emulator:Pixel_6_Pro")

        #expect(state.preferredDeviceID == "android-emulator:Pixel_6_Pro")
        #expect(state.selectedDeviceID == nil)
        #expect(state.workspace == nil)
    }

    @MainActor
    @Test("A device URL supersedes a pending launch intent without selecting a missing device")
    func deviceLinkBecomesLatestIntent() throws {
        let state = DesktopAppState()
        state.applyLaunchDeviceSelection("android-emulator:Pixel_6_Pro")
        let link = try DesktopDeviceLink(deviceID: "ios-simulator:807A9B12-CF88")

        state.openDeviceLink(link.url)

        #expect(state.preferredDeviceID == "ios-simulator:807A9B12-CF88")
        #expect(state.selectedDeviceID == nil)
    }

    @MainActor
    @Test("An invalid device URL is surfaced without replacing the current intent")
    func invalidDeviceLink() throws {
        let state = DesktopAppState()
        state.applyLaunchDeviceSelection("android-emulator:Pixel_6_Pro")
        let invalid = try #require(URL(string: "trail://device?id=other:device"))

        state.openDeviceLink(invalid)

        #expect(state.preferredDeviceID == "android-emulator:Pixel_6_Pro")
        #expect(state.presentedError?.technicalCode == "invalid_device_link")
    }

    private static func device(
        id: String,
        state: DesktopDeviceState = .started,
        presence: DesktopDevicePresence? = nil
    ) -> DesktopDevice {
        DesktopDevice(
            id: id,
            reference: id,
            platform: id.hasPrefix("ios") ? .iOS : .android,
            name: id,
            runtime: nil,
            state: state,
            readiness: .notProbed,
            diagnosticCode: nil,
            isPhysical: presence != nil,
            presence: presence
        )
    }
}

@Suite("Desktop observation mapping")
struct DesktopObservationMappingTests {
    @Test("Values and markers keep their order, and nothing is pulled before the consumer asks")
    func mapsLazilyInOrder() async throws {
        let (upstream, continuation) = AsyncThrowingStream.makeStream(
            of: TrailObserved<Int>.self,
            throwing: (any Error).self
        )
        let mapped = MappedValueCount()
        let stream = TrailDesktopService.desktopObservation(upstream, topic: "test") { value -> Int in
            mapped.increment()
            return value * 10
        }
        continuation.yield(.value(1, revision: 1))
        continuation.yield(.stale(TrailClientError(code: .timeout, message: "The connection was lost.", retryable: true)))
        continuation.yield(.value(2, revision: 2))
        continuation.yield(.current)
        continuation.yield(.dropped(count: 3))
        continuation.yield(.event(4, offset: 1))
        continuation.finish()
        // Nothing read yet: the mapping keeps no buffer of its own, so the client's buffer (latest
        // only for a state topic) is the one a slow consumer reads from.
        try await Task.sleep(for: .milliseconds(20))
        #expect(mapped.count == 0)

        var received: [String] = []
        for try await observed in stream {
            switch observed {
            case let .value(value): received.append("value \(value)")
            case .stale: received.append("stale")
            case .current: received.append("current")
            case .gap: received.append("gap")
            }
        }
        #expect(received == ["value 10", "stale", "value 20", "current", "gap", "value 40"])
        #expect(mapped.count == 3)
    }
}

/// Counts the values the mapping translated; the map closure is synchronous and `@Sendable`.
private final class MappedValueCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int { lock.withLock { value } }

    func increment() { lock.withLock { value += 1 } }
}
