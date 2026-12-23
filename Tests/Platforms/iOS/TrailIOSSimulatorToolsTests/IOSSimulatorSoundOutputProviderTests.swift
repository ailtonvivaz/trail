import Synchronization
import Testing
import TrailIOSSimulator
import TrailRuntime
import TrailTools
@testable import TrailIOSSimulatorTools

@Suite("Simulator sound output")
struct IOSSimulatorSoundOutputProviderTests {
    private final class Simulator: Sendable {
        let output: Mutex<String>
        let writes = Mutex<[String]>([])

        init(_ output: String) { self.output = Mutex(output) }

        var route: IOSSimulatorSoundRoute {
            IOSSimulatorSoundRoute(
                current: { self.output.withLock { $0 } },
                select: { uid in
                    self.output.withLock { $0 = uid }
                    self.writes.withLock { $0.append(uid) }
                }
            )
        }
    }

    private static let system = IOSSimulatorSoundRoute.systemDefault
    private static let silent = TrailMicrophoneDriver.silentUID
    private let device = try! DeviceID(namespace: .iOSSimulator, nativeIdentifier: "simulation")

    private func provider(_ simulator: Simulator) -> IOSSimulatorSoundOutputProvider {
        IOSSimulatorSoundOutputProvider(route: { _ in simulator.route }, hasDriver: { true })
    }

    @Test("Silence goes back to the output the simulator had")
    func silenceAndBack() async throws {
        let simulator = Simulator("usb")
        let provider = provider(simulator)
        let route = try await provider.apply(.silent, route: nil, deviceID: device)
        #expect(route == SoundOutputRoute(original: "usb", selected: Self.silent))
        #expect(try await provider.apply(.original, route: route, deviceID: device) == nil)
        #expect(simulator.writes.withLock { $0 } == [Self.silent, "usb"])
    }

    @Test("A simulator Trail never routed is left alone")
    func untouched() async throws {
        let simulator = Simulator("usb")
        #expect(try await provider(simulator).apply(.original, route: nil, deviceID: device) == nil)
        #expect(simulator.writes.withLock { $0 } == [])
    }

    @Test("An output chosen elsewhere meanwhile is the one that stays")
    func changedElsewhere() async throws {
        let simulator = Simulator("headphones")
        let route = SoundOutputRoute(original: "usb", selected: Self.silent)
        #expect(try await provider(simulator).apply(.original, route: route, deviceID: device) == nil)
        #expect(simulator.writes.withLock { $0 } == [])
    }

    @Test("Silence with no record of what came before ends in the Mac's output")
    func lostRecord() async throws {
        let simulator = Simulator(Self.silent)
        let route = try await provider(simulator).apply(.silent, route: nil, deviceID: device)
        #expect(route == SoundOutputRoute(original: Self.system, selected: Self.silent))
        #expect(simulator.writes.withLock { $0 } == [])
    }

    @Test("Levels join a process's clients and leave out the ones that never played")
    func levels() {
        #expect(SilentOutputLevel.byProcess([
            ["pid": 7, "peak": 0.2, "heard": 3], ["pid": 7, "peak": 0.6, "heard": 0.1], ["pid": 9, "peak": 0],
        ]) == [SilentOutputLevel(pid: 7, peak: 0.6, heardAgo: 0.1)])
    }
}
