import Foundation
import Synchronization
import Testing
@testable import TrailDaemon
import TrailRuntime

@Suite("Device ownership among the Trails on a Mac")
struct FileDeviceOwnershipRegistryTests {
    private let device = try! DeviceID(namespace: .iOSSimulator, nativeIdentifier: "4C6A71AA-C208-467E-88F1-306E0BF46F65")

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-owners-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func trail(
        _ folder: URL,
        pid: Int32,
        home: String,
        alive: @escaping @Sendable (Int32) -> Bool = { _ in true },
        acknowledgementTimeout: UInt64 = FileDeviceOwnershipRegistry.defaultAcknowledgementTimeoutNanoseconds,
        build: String = "uuid:this-build"
    ) -> FileDeviceOwnershipRegistry {
        FileDeviceOwnershipRegistry(
            directory: folder,
            dataHome: URL(fileURLWithPath: home),
            executable: URL(fileURLWithPath: "/w/\(home)/traild"),
            buildIdentity: build,
            processID: pid,
            processIsAlive: alive,
            acknowledgementTimeoutNanoseconds: acknowledgementTimeout
        )
    }

    @Test("A device another Trail drives is in use, naming that Trail; free once it lets go")
    func inUseUntilReleased() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = trail(folder, pid: 101, home: "/homes/first")
        let second = trail(folder, pid: 202, home: "/homes/second")

        let held = try first.acquire(device)
        #expect(first.foreignHolder(of: device) == nil)
        #expect(second.foreignHolder(of: device)?.dataHome == "/homes/first")
        do {
            _ = try second.acquire(device)
            Issue.record("A second Trail took a device the first one drives")
        } catch let error as TrailError {
            #expect(error.code == .deviceInUse)
            #expect(error.details.contains(.init(key: "holderDataHome", value: "/homes/first")))
            #expect(error.details.contains(.init(key: "holderProcessId", value: "101")))
        }

        held.release()
        #expect(second.foreignHolder(of: device) == nil)
        let taken = try second.acquire(device)
        taken.release()
    }

    @Test("Another Trail holding an Android device is seen by namespace; this Trail's own hold is not")
    func anotherTrailHoldsAndroidDevice() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = trail(folder, pid: 101, home: "/homes/first")
        let second = trail(folder, pid: 202, home: "/homes/second")
        let phone = try DeviceID(namespace: .androidDevice, nativeIdentifier: "TESTSERIAL01")
        let android: Set<DeviceNamespace> = [.androidDevice, .androidEmulator]

        let simulator = try first.acquire(device)
        #expect(second.anotherTrailHoldsDevice(in: android) == false)
        let held = try first.acquire(phone)
        #expect(second.anotherTrailHoldsDevice(in: android) == true)
        #expect(first.anotherTrailHoldsDevice(in: android) == false)
        held.release()
        #expect(second.anotherTrailHoldsDevice(in: android) == false)
        simulator.release()
    }

    @Test("Taking over: the holder lets go, and the device waits for the Trail that asked")
    func takeOver() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let holder = trail(folder, pid: 101, home: "/homes/holder")
        let asker = trail(folder, pid: 202, home: "/homes/asker")

        let held = Mutex<(any DeviceOwnership)?>(try holder.acquire(device))
        let asked = Mutex<[DeviceHolder]>([])
        holder.watchReleaseRequests { _, requester in
            asked.withLock { $0.append(requester) }
            held.withLock { $0?.release(); $0 = nil }
        }
        defer { holder.stopWatching() }

        let previous = try await asker.requestRelease(device, timeoutNanoseconds: 10_000_000_000)
        #expect(previous?.dataHome == "/homes/holder")
        #expect(asked.withLock { $0.map(\.dataHome) } == ["/homes/asker"])

        // The holder's clients reconnect before the asker opens its Session: still in use.
        #expect(throws: TrailError.self) { _ = try holder.acquire(device) }
        #expect(holder.foreignHolder(of: device)?.dataHome == "/homes/asker")

        let mine = try asker.acquire(device)
        defer { mine.release() }
        #expect(!FileManager.default.fileExists(
            atPath: folder.appendingPathComponent("ios-simulator_4C6A71AA-C208-467E-88F1-306E0BF46F65.release.json").path
        ))
    }

    @Test("Asking for a free device asks nobody")
    func freeDevice() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let asker = trail(folder, pid: 202, home: "/homes/asker")
        #expect(try await asker.requestRelease(device, timeoutNanoseconds: 1_000_000_000) == nil)
    }

    @Test("A holder that never answers fails the take over fast, naming it, and withdraws the request")
    func unresponsiveHolder() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let holder = trail(folder, pid: 101, home: "/homes/holder")
        let asker = trail(folder, pid: 202, home: "/homes/asker", acknowledgementTimeout: 100_000_000)
        let held = try holder.acquire(device)
        defer { held.release() }

        let started = ContinuousClock.now
        do {
            _ = try await asker.requestRelease(device, timeoutNanoseconds: 10_000_000_000)
            Issue.record("A take over from a holder that never answered succeeded")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
            #expect(error.details.contains(.init(key: "reason", value: "holder_unresponsive")))
            #expect(error.details.contains(.init(key: "holderDataHome", value: "/homes/holder")))
            #expect(error.details.contains(.init(key: "holderProcessId", value: "101")))
            #expect(error.details.contains(.init(key: "holderExecutable", value: "/w//homes/holder/traild")))
            let remediation = error.details.first { $0.key == "remediation" }?.value
            #expect(remediation?.contains("TRAIL_HOME='/homes/holder' trail daemon stop") == true)
        }
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(holder.foreignHolder(of: device) == nil)
    }

    @Test("A holder of another build may predate the answer: it gets the whole wait to let go")
    func otherBuildGetsWholeWait() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let holder = trail(folder, pid: 101, home: "/homes/holder", build: "uuid:older-build")
        let asker = trail(folder, pid: 202, home: "/homes/asker", acknowledgementTimeout: 50_000_000)
        let held = Mutex<(any DeviceOwnership)?>(try holder.acquire(device))
        // An older holder: lets go after a while (six acknowledgement windows) and never writes an answer.
        let letGo = Task {
            try await Task.sleep(nanoseconds: 300_000_000)
            held.withLock { $0?.release(); $0 = nil }
        }
        defer { letGo.cancel() }

        let previous = try await asker.requestRelease(device, timeoutNanoseconds: 5_000_000_000)
        #expect(previous?.dataHome == "/homes/holder")
    }

    @Test("A holder that answers but keeps the device past the deadline says where it is")
    func holder_still_releasing() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let holder = trail(folder, pid: 101, home: "/homes/holder")
        let asker = trail(folder, pid: 202, home: "/homes/asker")
        let held = try holder.acquire(device)
        defer { held.release() }
        holder.watchReleaseRequests { deviceID, _ in
            holder.reportReleasePhase(deviceID, .recovering)
        }
        defer { holder.stopWatching() }

        do {
            _ = try await asker.requestRelease(device, timeoutNanoseconds: 1_000_000_000)
            Issue.record("A take over from a holder that kept the device succeeded")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
            #expect(error.details.contains(.init(key: "reason", value: "holder_still_releasing")))
            #expect(error.details.contains(.init(key: "holderPhase", value: "recovering")))
        }
        #expect(holder.foreignHolder(of: device) == nil)
    }

    @Test("A holder whose first answer could not let go is asked again until it does")
    func askedAgainUntilReleased() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let holder = trail(folder, pid: 101, home: "/homes/holder")
        let asker = trail(folder, pid: 202, home: "/homes/asker")
        let held = Mutex<(any DeviceOwnership)?>(try holder.acquire(device))
        let calls = Mutex(0)
        holder.watchReleaseRequests { deviceID, _ in
            let call = calls.withLock { $0 += 1; return $0 }
            // The Session is still ending on the first call; the device goes on the second.
            if call == 1 {
                holder.reportReleasePhase(deviceID, .retiring)
            } else {
                held.withLock { $0?.release(); $0 = nil }
            }
        }
        defer { holder.stopWatching() }

        let previous = try await asker.requestRelease(device, timeoutNanoseconds: 10_000_000_000)
        #expect(previous?.dataHome == "/homes/holder")
        #expect(calls.withLock { $0 } >= 2)
        #expect(!FileManager.default.fileExists(
            atPath: folder.appendingPathComponent("ios-simulator_4C6A71AA-C208-467E-88F1-306E0BF46F65.release-ack.json").path
        ))
    }

    @Test("A request from a Trail that is gone reserves nothing")
    func deadAsker() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let alive = Mutex<Set<Int32>>([101, 202])
        let isAlive: @Sendable (Int32) -> Bool = { pid in alive.withLock { $0.contains(pid) } }
        let holder = trail(folder, pid: 101, home: "/homes/holder", alive: isAlive)
        let asker = trail(folder, pid: 202, home: "/homes/asker", alive: isAlive)

        let held = try holder.acquire(device)
        await #expect(throws: TrailError.self) {
            _ = try await asker.requestRelease(device, timeoutNanoseconds: 100_000_000)
        }
        // Put a request back by hand and let its Trail die.
        let request = folder.appendingPathComponent("ios-simulator_4C6A71AA-C208-467E-88F1-306E0BF46F65.release.json")
        let body = #"{"requester":{"processID":202,"dataHome":"/homes/asker","sinceMilliseconds":0},"requestedAtMilliseconds":\#(Int64(Date().timeIntervalSince1970 * 1_000))}"#
        try Data(body.utf8).write(to: request)
        alive.withLock { _ = $0.remove(202) }
        held.release()

        let again = try holder.acquire(device)
        again.release()
    }

    private func waitUntil(_ what: String, _ condition: @Sendable () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            if ContinuousClock.now > deadline {
                Issue.record("Timed out waiting for \(what)")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("A request is seen from the folder's events, not from an interval")
    func requestWakesTheHolderAtOnce() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let holder = trail(folder, pid: 101, home: "/homes/holder")
        let asker = trail(folder, pid: 202, home: "/homes/asker")
        let held = Mutex<(any DeviceOwnership)?>(try holder.acquire(device))
        holder.watchReleaseRequests { _, _ in
            held.withLock { $0?.release(); $0 = nil }
        }
        defer { holder.stopWatching() }

        // The holder's idle interval is the safety net (30 s): only the folder's event wakes it in time.
        let started = ContinuousClock.now
        let previous = try await asker.requestRelease(device, timeoutNanoseconds: 10_000_000_000)
        #expect(previous?.dataHome == "/homes/holder")
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test("A wait whose timeout fires at once still returns")
    func waitWithImmediateTimeoutReturns() async {
        let signal = DirectoryChangeSignal()
        for timeout: UInt64 in [0, 1, 1_000_000] {
            let seen = signal.generation()
            let result = await withTaskGroup(of: UInt64?.self) { group in
                group.addTask { await signal.wait(after: seen, timeoutNanoseconds: timeout) }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    return UInt64.max
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            #expect(result == seen)
        }
    }

    @Test("Who holds a device is signalled when another Trail takes it or lets it go")
    func holderChangesFollowOtherTrails() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let observer = trail(folder, pid: 101, home: "/homes/observer")
        let other = trail(folder, pid: 202, home: "/homes/other")
        let signals = Mutex(0)
        let consumer = Task {
            for await _ in observer.holderChanges() { signals.withLock { $0 += 1 } }
        }
        defer { consumer.cancel() }
        try await waitUntil("the first signal") { signals.withLock { $0 } >= 1 }

        let beforeTake = signals.withLock { $0 }
        let held = try other.acquire(device)
        try await waitUntil("the take") { signals.withLock { $0 } > beforeTake }
        #expect(observer.foreignHolder(of: device)?.dataHome == "/homes/other")

        let beforeRelease = signals.withLock { $0 }
        held.release()
        try await waitUntil("the release") {
            signals.withLock { $0 } > beforeRelease && observer.foreignHolder(of: device) == nil
        }
    }

    @Test("A Wi-Fi heartbeat lease excludes other Trails, allows this Trail's own Session and stays out of ownedDevices")
    func heartbeatLeaseCoordinatesAcrossTrails() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let phone = try DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008150-001A2B3C4D5E6F70")
        let first = trail(folder, pid: 101, home: "/homes/first")
        let second = trail(folder, pid: 202, home: "/homes/second")

        let heartbeat = try #require(first.acquireHeartbeat(phone))
        // Holding only a heartbeat shows as foreignHolder to other Trails, blocks their heartbeat and Session,
        // but does NOT mark the device as Session-owned in `ownedDevices()`.
        #expect(first.foreignHolder(of: phone) == nil)
        #expect(second.foreignHolder(of: phone)?.dataHome == "/homes/first")
        #expect(second.acquireHeartbeat(phone) == nil)
        #expect(throws: TrailError.self) { _ = try second.acquire(phone) }

        var ownedIterator = first.ownedDevices().makeAsyncIterator()
        let initialOwned = await ownedIterator.next()
        #expect(initialOwned == [])

        // The same Trail can open a Session while holding the heartbeat; releasing the Session keeps the heartbeat.
        let session = try first.acquire(phone)
        let afterSession = await ownedIterator.next()
        #expect(afterSession == [phone])
        session.release()
        #expect(second.foreignHolder(of: phone)?.dataHome == "/homes/first")
        #expect(second.acquireHeartbeat(phone) == nil)

        heartbeat.release()
        #expect(second.foreignHolder(of: phone) == nil)
        let secondHeartbeat = try #require(second.acquireHeartbeat(phone))
        secondHeartbeat.release()
    }

    @Test("A Session held by one Trail blocks another Trail's Wi-Fi heartbeat")
    func sessionBlocksOtherTrailHeartbeat() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let phone = try DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008150-001A2B3C4D5E6F70")
        let first = trail(folder, pid: 101, home: "/homes/first")
        let second = trail(folder, pid: 202, home: "/homes/second")

        let session = try first.acquire(phone)
        #expect(second.acquireHeartbeat(phone) == nil)
        session.release()
        let secondHeartbeat = try #require(second.acquireHeartbeat(phone))
        secondHeartbeat.release()
    }

    @Test("Taking over a device held only by a Wi-Fi heartbeat surrenders the heartbeat cleanly")
    func takeOverHeartbeatOnlyHolder() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let phone = try DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008150-001A2B3C4D5E6F70")
        let holder = trail(folder, pid: 101, home: "/homes/holder")
        let asker = trail(folder, pid: 202, home: "/homes/asker")

        let heartbeat = Mutex<(any DeviceOwnership)?>(try #require(holder.acquireHeartbeat(phone)))
        let surrendered = Mutex<[DeviceID]>([])
        holder.watchHeartbeatReleaseRequests { deviceID in
            surrendered.withLock { $0.append(deviceID) }
            heartbeat.withLock { $0?.release(); $0 = nil }
        }
        defer { holder.stopWatching() }

        let previous = try await asker.requestRelease(phone, timeoutNanoseconds: 10_000_000_000)
        #expect(previous?.dataHome == "/homes/holder")
        #expect(surrendered.withLock { $0 } == [phone])

        // While the reservation stands, the previous holder cannot grab the heartbeat back; the asker can.
        #expect(holder.acquireHeartbeat(phone) == nil)
        let taken = try #require(asker.acquireHeartbeat(phone))
        defer { taken.release() }
        #expect(holder.foreignHolder(of: phone)?.dataHome == "/homes/asker")
    }
}
