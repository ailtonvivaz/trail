import Synchronization
import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Daemon Session signal relays")
struct DaemonSessionSignalRelaysTests {
    @Test("A device transition ends that device's relays, waits for their release and keeps the others")
    func closeEndsOnlyTheDevice() async throws {
        let relays = DaemonSessionSignalRelays()
        let target = try #require(DeviceID(rawValue: "android-emulator:Fold"))
        let other = try #require(DeviceID(rawValue: "android-emulator:Other"))
        let released = Mutex<[String]>([])

        func relay(_ name: String, on deviceID: DeviceID) -> Task<Void, Never> {
            let id = relays.nextID()
            // Stands for the Runner push: never ends on its own.
            let (changes, _) = AsyncStream<Void>.makeStream()
            let task = Task {
                for await _ in changes {}
                released.withLock { $0.append(name) }
                relays.remove(id)
            }
            relays.register(id, deviceID: deviceID, relay: task)
            return task
        }

        _ = relay("screen", on: target)
        _ = relay("fold", on: target)
        let survivor = relay("other", on: other)

        await relays.close(deviceID: target)

        #expect(Set(released.withLock { $0 }) == ["screen", "fold"])
        #expect(!survivor.isCancelled)
        survivor.cancel()
        await survivor.value
    }
}
