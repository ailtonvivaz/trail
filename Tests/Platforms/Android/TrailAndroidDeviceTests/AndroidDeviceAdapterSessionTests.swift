import Foundation
import Synchronization
import Testing
import TrailAndroidADB
import TrailAndroidShared
import TrailRuntime
import TrailRuntimeTestSupport

@testable import TrailAndroidDevice

private actor StubMaterializer: AndroidRunnerArtifactMaterializing {
    func materialize(inputs: AndroidRunnerArtifactInputs) async throws -> AndroidRunnerArtifact {
        let identities = AndroidRunnerArtifactIdentities.approved
        return AndroidRunnerArtifact(
            rootDirectory: inputs.cacheDirectory,
            manifest: AndroidRunnerArtifactManifest(
                artifactGeneration: "artifact-1",
                buildIdentity: "build-1",
                applicationID: identities.applicationID,
                instrumentationRunner: identities.instrumentationRunner,
                metadataProviderAuthority: identities.metadataProviderAuthority,
                protocolMajor: identities.protocolMajor,
                protocolMinor: identities.protocolMinor,
                versionCode: 1,
                versionName: "1.0",
                apk: "runner.apk",
                apkSHA256: String(repeating: "a", count: 64)
            ),
            cacheIdentity: "cache-1"
        )
    }
}

private actor StubInstaller: AndroidRunnerInstalling {
    private(set) var installedSerials: [String] = []
    private(set) var invalidatedSerials: [String] = []

    func ensureInstalled(
        artifact: AndroidRunnerArtifact,
        target: AndroidRunnerInstallTarget,
        adbExecutable _: String,
        timeoutNanoseconds _: UInt64,
        forceReinstall _: Bool
    ) async throws -> AndroidRunnerInstallReceipt {
        installedSerials.append(target.serial)
        return AndroidRunnerInstallReceipt(
            target: target,
            artifactGeneration: artifact.manifest.artifactGeneration,
            versionCode: artifact.manifest.versionCode,
            outcome: .installed
        )
    }

    func invalidate(serial: String) {
        invalidatedSerials.append(serial)
    }
}

private actor StubOpener: AndroidRunnerSessionOpening {
    private(set) var openedSerials: [String] = []
    private(set) var openedDevices: [DeviceID] = []

    func open(
        adbPath _: String,
        executor _: any AndroidCommandExecuting,
        serial: String,
        guestPort _: UInt16,
        expectation: AndroidRunnerHandshakeExpectation,
        secret _: Data,
        policy _: RuntimePolicy
    ) async throws -> any AndroidRunnerSessionCapabilityConnection {
        openedSerials.append(serial)
        openedDevices.append(expectation.generationToken.deviceID)
        return FakeRunner()
    }
}

/// An `am instrument` that runs until terminated or its waiter is cancelled.
private final class StubRunnerProcess: AndroidRunnerRunningProcess, Sendable {
    let identity = UUID()
    private let state = Mutex<(ended: Bool, waiters: [UUID: CheckedContinuation<Void, Never>])>((false, [:]))

    func wait() async throws -> AndroidCommandResult {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumeNow = state.withLock { value -> Bool in
                    if value.ended || Task.isCancelled { return true }
                    value.waiters[id] = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.waiters.removeValue(forKey: id) }?.resume()
        }
        try Task.checkCancellation()
        return AndroidCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
    }

    func waitUntilTerminal() async {
        _ = try? await wait()
    }

    func terminate() async -> AndroidCommandResult? {
        let waiters = state.withLock { value in
            value.ended = true
            defer { value.waiters.removeAll() }
            return Array(value.waiters.values)
        }
        for waiter in waiters { waiter.resume() }
        return AndroidCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
    }
}

private struct StubProcessExecutor: AndroidRunnerProcessExecuting {
    func start(_: AndroidCommand) -> any AndroidRunnerRunningProcess { StubRunnerProcess() }
}

private let motoWithBoot = AndroidDeviceIdentity(
    serialNumber: "TESTSERIAL01", manufacturer: "motorola", model: "moto g54 5G",
    releaseVersion: "15", sdkLevel: 35, bootID: "boot-1"
)

private final class MutableIdentities: AndroidDeviceIdentityReading, Sendable {
    private let state: Mutex<[String: AndroidDeviceIdentity]>

    init(bySerial: [String: AndroidDeviceIdentity]) {
        state = Mutex(bySerial)
    }

    func set(_ identity: AndroidDeviceIdentity, for adbSerial: String) {
        state.withLock { $0[adbSerial] = identity }
    }

    func read(adbSerial: String) async throws -> AndroidDeviceIdentity {
        guard let identity = state.withLock({ $0[adbSerial] }) else {
            throw ADBServerError.failed(service: "shell:getprop", reason: "unknown serial")
        }
        return identity
    }
}

private struct Rig {
    let tracker = ScriptedTracker()
    let shell = DeviceShell()
    let opener = StubOpener()
    let installer = StubInstaller()
    let identities: MutableIdentities
    let clock: any RuntimeClock
    let adapter: AndroidDeviceAdapter
    let adapterPresence: AndroidPhysicalDevicePresence

    init(
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        rebootTimeoutNanoseconds: UInt64 = 5_000_000_000,
        bootCompletedPollIntervalNanoseconds: UInt64 = 5_000_000
    ) {
        let identities = MutableIdentities(bySerial: ["TESTSERIAL01": motoWithBoot])
        self.identities = identities
        self.clock = clock
        let presence = AndroidPhysicalDevicePresence(
            tracker: tracker,
            identityReader: identities
        )
        adapterPresence = presence
        adapter = AndroidDeviceAdapter(
            runnerSetup: AndroidDeviceRunnerSetup(
                adbPath: "adb",
                artifactInputs: AndroidRunnerArtifactInputs(
                    cacheDirectory: URL(fileURLWithPath: "/tmp/trail-tests-runner-cache"),
                    sources: []
                ),
                guestPort: 38_173,
                unlockPollIntervalNanoseconds: 5_000_000,
                rebootTimeoutNanoseconds: rebootTimeoutNanoseconds,
                bootCompletedPollIntervalNanoseconds: bootCompletedPollIntervalNanoseconds
            ),
            presence: presence,
            clock: clock,
            commandExecutor: shell,
            artifactMaterializer: StubMaterializer(),
            installer: installer,
            processSupervisor: AndroidRunnerProcessSupervisor(
                processExecutor: StubProcessExecutor(),
                commandExecutor: shell
            ),
            sessionOpener: opener
        )
    }

    /// Plugs the phone in and returns its descriptor once identified.
    func plugIn(transportID: String = "44") async throws -> DeviceDescriptor {
        async let devices = adapter.discoverDevices()
        while tracker.subscriptions == 0 { await Task.yield() }
        tracker.send("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:\(transportID)")
        return try #require(try await devices.first)
    }

    func route(of device: DeviceDescriptor) async -> AndroidPhysicalRoute? {
        await adapterPresence.current().devices.first { $0.deviceID == device.deviceID }?.activeRoute
    }

    func token(for device: DeviceDescriptor, bootIdentity: String = "boot-1") -> GenerationToken {
        GenerationToken(
            daemonBootID: "daemon", deviceID: device.deviceID, bootIdentity: bootIdentity, ordinal: 1, sessionID: "s1"
        )
    }
}

@Suite("Android physical device Session setup", .timeLimit(.minutes(1)))
struct AndroidDeviceAdapterSessionTests {
    @Test("An unlocked phone gets a Runner on its route; the generation follows that route until it ends")
    func opensOnRoute() async throws {
        let rig = Rig()
        defer { Task { _ = await rig.adapter.shutdownAdapter() } }
        let device = try await rig.plugIn()
        #expect(device.bootIdentity == "boot-1")

        let session = try await rig.adapter.createSession(for: device, token: rig.token(for: device), policy: .default)
        let connection = try #require(session as? AndroidDeviceSessionConnection)
        #expect(await rig.opener.openedSerials == ["TESTSERIAL01"])
        #expect(await rig.opener.openedDevices == [device.deviceID])
        #expect(await rig.installer.installedSerials == ["TESTSERIAL01"])
        #expect(await connection.deviceLockState() == .unlocked)
        #expect(await rig.adapter.livePowerState(of: device.deviceID) == .started)
        // Unlike the emulator, no curated `adb reverse` set: each rule opens a Mac port to every app.
        #expect(await rig.shell.commandLog.allSatisfy { !$0.contains("reverse") })

        // A replug is another transport: the live generation is over for the power watch.
        rig.tracker.send("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:54")
        while await rig.adapter.livePowerState(of: device.deviceID) != .unavailable { await Task.yield() }

        // Its teardown releases the route; the device is usable again for the next generation.
        _ = await connection.shutdown()
        #expect(await rig.adapter.livePowerState(of: device.deviceID) == .started)
    }

    @Test("A Session opened over Wi‑Fi sees the cable of the same boot as the preferred route")
    func cablePlugInUnderWifiSession() async throws {
        let rig = Rig()
        defer { Task { _ = await rig.adapter.shutdownAdapter() } }
        let wifiSerial = "adb-TESTSERIAL01-aBcDeF._adb-tls-connect._tcp"
        rig.identities.set(motoWithBoot, for: wifiSerial)
        async let devices = rig.adapter.discoverDevices()
        while rig.tracker.subscriptions == 0 { await Task.yield() }
        rig.tracker.send("\(wifiSerial) device model:moto_g54_5G transport_id:47")
        let device = try #require(try await devices.first)
        let connection = try await rig.adapter.createSession(for: device, token: rig.token(for: device), policy: .default)
        #expect(await rig.opener.openedSerials == [wifiSerial])
        #expect(await rig.adapter.livePreferredRouteAvailable(of: device.deviceID) == false)

        rig.tracker.send("""
        \(wifiSerial) device model:moto_g54_5G transport_id:47
        TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:54
        """)
        while await rig.adapter.livePreferredRouteAvailable(of: device.deviceID) == false { await Task.yield() }
        #expect(await rig.adapter.livePowerState(of: device.deviceID) == .started)

        // After the teardown there is no live generation: nothing to move.
        _ = await connection.shutdown()
        #expect(await rig.adapter.livePreferredRouteAvailable(of: device.deviceID) == false)
    }

    @Test("Right after a boot the Session comes up locked and starts the Runner at the first unlock")
    func waitsForFirstUnlock() async throws {
        let rig = Rig()
        defer { Task { _ = await rig.adapter.shutdownAdapter() } }
        await rig.shell.setUserStorage("false")
        let device = try await rig.plugIn()

        let session = try await rig.adapter.createSession(for: device, token: rig.token(for: device), policy: .default)
        let connection = try #require(session as? AndroidDeviceSessionConnection)
        #expect(await connection.deviceLockState() == .locked)
        #expect(await rig.opener.openedSerials.isEmpty)

        await rig.shell.setUserStorage("true")
        while await connection.deviceLockState() != .unlocked { await Task.yield() }
        #expect(await rig.opener.openedSerials == ["TESTSERIAL01"])
        _ = await connection.shutdown()
    }

    @Test("A failed operation waits for adb's push before calling the route lost, and only that long")
    func routeLossFollowsAdbPush() async throws {
        let rig = Rig()
        defer { Task { _ = await rig.adapter.shutdownAdapter() } }
        let device = try await rig.plugIn()
        let presence = try #require(await rig.route(of: device))

        // Nothing changes: the route is there, the answer comes after the settle bound.
        #expect(await !rig.adapter.generationRouteLost(device.deviceID, route: presence))

        // The cable comes out a moment after the Runner noticed.
        async let lost = rig.adapter.generationRouteLost(device.deviceID, route: presence)
        try await Task.sleep(nanoseconds: 50_000_000)
        rig.tracker.send("")
        #expect(await lost)
    }

    @Test("A quarantined generation whose cable was pulled is proven absent over the same boot's Wi-Fi route")
    func recoversOverTheSameBootNetworkRoute() async throws {
        let rig = Rig()
        defer { Task { _ = await rig.adapter.shutdownAdapter() } }
        let wifiSerial = "adb-TESTSERIAL01-aBcDeF._adb-tls-connect._tcp"
        rig.identities.set(motoWithBoot, for: wifiSerial)
        let device = try await rig.plugIn()
        let connection = try await rig.adapter.createSession(for: device, token: rig.token(for: device), policy: .default)

        // The cable comes out; the same boot stays reachable over Wi-Fi.
        await rig.shell.setGone(["TESTSERIAL01"])
        // Retiring runs the teardown first, as the runtime does: it cannot prove absence over the
        // vanished serial, and it unbinds the generation's live route before quarantine recovery.
        let teardown = await connection.shutdown()
        #expect(!teardown.resourceAbsenceProven)
        rig.tracker.send("\(wifiSerial) device model:moto_g54_5G transport_id:47")
        // The route shows before the phone's boot identity is read over it.
        while true {
            let observed = await rig.adapterPresence.current().devices.first
            if observed?.identity?.bootID == "boot-1", observed?.activeRoute?.adbSerial == wifiSerial { break }
            await Task.yield()
        }
        let before = await rig.shell.commandLog.count

        let report = await rig.adapter.recoverSessionAbsence(for: device.deviceID)

        #expect(report.resourceAbsenceProven)
        let recovery = await rig.shell.commandLog.dropFirst(before)
        let guest = recovery.filter { $0.first == "-s" }
        #expect(guest.contains { $0.contains("force-stop") })
        #expect(guest.allSatisfy { $0[1] == wifiSerial })
        #expect(await rig.adapter.livePowerState(of: device.deviceID) == .started)
    }

    @Test("A token for another boot is refused before anything starts")
    func refusesOtherBoot() async throws {
        let rig = Rig()
        defer { Task { _ = await rig.adapter.shutdownAdapter() } }
        let device = try await rig.plugIn()
        do {
            _ = try await rig.adapter.createSession(
                for: device, token: rig.token(for: device, bootIdentity: "boot-0"), policy: .default
            )
            Issue.record("createSession should fail")
        } catch let failure as SessionSetupFailure {
            #expect(failure.error.code == .deviceNotReady)
            #expect(failure.resourceAbsenceProven)
        }
        #expect(await rig.opener.openedSerials.isEmpty)
        #expect(await rig.adapter.livePowerState(of: device.deviceID) == .started)
    }

    @Test("One generation per device: a second Session waits for the first to end")
    func oneGenerationPerDevice() async throws {
        let rig = Rig()
        defer { Task { _ = await rig.adapter.shutdownAdapter() } }
        let device = try await rig.plugIn()
        let first = try await rig.adapter.createSession(for: device, token: rig.token(for: device), policy: .default)
        await #expect(throws: SessionSetupFailure.self) {
            _ = try await rig.adapter.createSession(
                for: device,
                token: GenerationToken(
                    daemonBootID: "daemon", deviceID: device.deviceID, bootIdentity: "boot-1",
                    ordinal: 2, sessionID: "s2"
                ),
                policy: .default
            )
        }
        _ = await first.shutdown()
    }

    @Test("Restart sends adb reboot and waits for a new boot_id and sys.boot_completed")
    func restartWaitsForNewBoot() async throws {
        let rig = Rig()
        defer { Task { _ = await rig.adapter.shutdownAdapter() } }
        let device = try await rig.plugIn(transportID: "44")
        #expect(device.bootIdentity == "boot-1")

        let rebootTask = Task { try await rig.adapter.restartDevice(device.deviceID) }
        while await rig.shell.rebootSerials.isEmpty { await Task.yield() }
        #expect(await rig.shell.rebootSerials == ["TESTSERIAL01"])

        // The device drops off adb, then returns on a new transport with boot-2.
        await rig.shell.setBootCompleted("0")
        rig.tracker.send("")
        rig.identities.set(
            AndroidDeviceIdentity(
                serialNumber: "TESTSERIAL01", manufacturer: "motorola", model: "moto g54 5G",
                releaseVersion: "15", sdkLevel: 35, bootID: "boot-2"
            ),
            for: "TESTSERIAL01"
        )
        rig.tracker.send("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:55")
        await rig.shell.setBootCompleted("1")

        let result = try await rebootTask.value
        #expect(!result.wasStopped)
        #expect(result.device.bootIdentity == "boot-2")
        #expect(result.device.observedState == .started)
    }

    @Test("A device that returned from outside forgets its Runner install record once on the next Session")
    func returnedDeviceInvalidatesInstallerOnce() async throws {
        let rig = Rig()
        defer { Task { _ = await rig.adapter.shutdownAdapter() } }
        let device = try await rig.plugIn()

        await rig.adapter.deviceReturned(device.deviceID)
        let first = try await rig.adapter.createSession(for: device, token: rig.token(for: device), policy: .default)
        _ = await first.shutdown()
        #expect(await rig.installer.invalidatedSerials == ["TESTSERIAL01"])

        let second = try await rig.adapter.createSession(
            for: device,
            token: GenerationToken(
                daemonBootID: "daemon", deviceID: device.deviceID, bootIdentity: "boot-1",
                ordinal: 2, sessionID: "s2"
            ),
            policy: .default
        )
        _ = await second.shutdown()
        #expect(await rig.installer.invalidatedSerials == ["TESTSERIAL01"])
    }

    @Test("Restart times out cleanly when the device never returns with a new boot_id")
    func restartTimesOut() async throws {
        let clock = FakeRuntimeClock(now: 1_000)
        let rig = Rig(clock: clock, rebootTimeoutNanoseconds: 500_000_000)
        defer { Task { _ = await rig.adapter.shutdownAdapter() } }
        let device = try await rig.plugIn(transportID: "44")

        let rebootTask = Task { try await rig.adapter.restartDevice(device.deviceID) }
        while await rig.shell.rebootSerials.isEmpty { await Task.yield() }
        await clock.advance(toSleepUntil: 1_000 + 500_000_000)

        do {
            _ = try await rebootTask.value
            Issue.record("restartDevice should time out")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
            #expect(error.retryable)
        }
    }
}
