import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

/// Measures the slim mechanism against a real booted Simulator. Opt-in, and WRITING: it unloads
/// and reloads system jobs in the guest.
///
///     TRAIL_LIVE_SLIM_UDID=<udid> swift test --filter SimulatorSlimLive
///
/// Run it only on a disposable Simulator no daemon or Runner is driving.
private let liveSlimUDID = ProcessInfo.processInfo.environment["TRAIL_LIVE_SLIM_UDID"]

/// A shut-down, disposable Simulator to cold-boot slim through the adapter. Opt-in and WRITING:
///
///     TRAIL_LIVE_SLIM_BOOT_UDID=<udid> swift test --filter SimulatorSlimColdBootLive
private let liveSlimBootUDID = ProcessInfo.processInfo.environment["TRAIL_LIVE_SLIM_BOOT_UDID"]

@Suite(
    "Simulator slim live (unloads and reloads guest jobs)",
    .enabled(if: liveSlimUDID != nil),
    .serialized
)
struct SimulatorSlimLiveTests {
    @Test("The sampler counts a real guest tree in well under half a second")
    func samplesARealGuest() throws {
        let udid = try #require(liveSlimUDID)
        let clock = ContinuousClock()
        var sample: LaunchdSimProcessSample?
        let elapsed = clock.measure {
            sample = LaunchdSimProcessSampler().sample(udid: udid, topCount: 5)
        }
        let measured = try #require(sample, "the Simulator must be booted")

        print(
            "processes=\(measured.processCount) footprintMB=\(measured.physicalFootprintMegabytes) "
                + "load1=\(measured.hostLoadAverage1m) swapMB=\(measured.hostSwapUsedBytes / 1_048_576) "
                + "elapsed=\(elapsed) top=\(measured.heaviest.map { "\($0.name):\($0.physicalFootprintBytes / 1_048_576)" })"
        )
        #expect(measured.processCount > 10)
        #expect(measured.physicalFootprintBytes > 0)
        #expect(elapsed < .milliseconds(500))
    }

    @Test("The guest's own view is readable, and lists jobs with and without a PID")
    func readsTheGuestView() async throws {
        let udid = try #require(liveSlimUDID)
        let control = SimulatorLaunchdControl(udid: udid, commandExecutor: SubprocessCommandExecutor())

        let running = try await control.runningLabels()
        let disabled = try await control.disabledLabels()

        print("running=\(running.count) disabled=\(disabled.count)")
        #expect(running.contains("com.apple.SpringBoard"))
    }

    @Test("A feature goes off and comes back on in the running guest, without a reboot")
    func unloadsAndReloadsAFeature() async throws {
        let udid = try #require(liveSlimUDID)
        let executor = SubprocessCommandExecutor()
        let control = SimulatorLaunchdControl(udid: udid, commandExecutor: executor)
        let inventory = try await LiveRuntime.inventory(udid: udid, executor: executor)
        let catalog = try SimulatorFeatureCatalog.bundled()
        let feature = try #require(catalog.feature(SimulatorFeatureID("telemetry-diagnostics")))
        let jobs = inventory.jobs(for: feature.labels)
        #expect(!jobs.isEmpty)

        let off = await control.bootout(labels: jobs.map(\.label))
        print("bootout labels=\(jobs.count) calls=\(off.guestCallCount) elapsedMs=\(off.elapsedNanoseconds / 1_000_000)")
        let afterOff = try await control.runningLabels()
        #expect(afterOff.intersection(Set(jobs.map(\.label))) == [])

        let on = await control.bootstrap(jobs: jobs)
        print("bootstrap labels=\(jobs.count) calls=\(on.guestCallCount) elapsedMs=\(on.elapsedNanoseconds / 1_000_000)")
        #expect(on.isComplete)
        #expect(on.guestCallCount == 1)
        // Bringing a feature back takes at most two seconds.
        #expect(on.elapsedNanoseconds < 2_000_000_000)
    }

    @Test("Reconciliation of a live slim proves itself against the guest")
    func reconcilesALiveSlim() async throws {
        let udid = try #require(liveSlimUDID)
        let executor = SubprocessCommandExecutor()
        let control = SimulatorLaunchdControl(udid: udid, commandExecutor: executor)
        let inventory = try await LiveRuntime.inventory(udid: udid, executor: executor)
        let catalog = try SimulatorFeatureCatalog.bundled()
        let feature = try #require(catalog.feature(SimulatorFeatureID("apple-apps-content")))
        let jobs = inventory.jobs(for: feature.labels)

        _ = await control.bootout(labels: jobs.map(\.label))
        let state = await SimulatorProfileReconciler(control: control).reconcile(
            desiredDisabled: Set(jobs.map(\.label)),
            phase: .live,
            catalogVersion: catalog.version,
            runtimeBuild: inventory.runtimeBuild
        )
        print("condition=\(state.condition.rawValue) running-but-disabled=\(state.runningButDisabled)")
        #expect(state.condition == .slim)

        _ = await control.bootstrap(jobs: jobs)
    }
}

private enum LiveRuntime {
    /// The runtime of the device under test, scanned from the root simctl reports for it.
    static func inventory(
        udid: String,
        executor: any SimulatorCommandExecuting
    ) async throws -> RuntimeLaunchdInventory {
        let devices = try await executor.run(
            SimulatorCommand(
                executable: "/usr/bin/xcrun",
                arguments: ["simctl", "list", "devices", udid, "--json"]
            ),
            timeoutNanoseconds: 30_000_000_000
        )
        let identifier = try #require(
            IOSSimulatorDiscoveryParser()
                .parse(Data(devices.standardOutput.utf8), observedMonotonicNanoseconds: 0)
                .first { $0.deviceID.nativeIdentifier == udid }?
                .runtime
        )
        let runtimes = try await executor.run(
            SimulatorCommand(
                executable: "/usr/bin/xcrun",
                arguments: ["simctl", "list", "runtimes", "--json"]
            ),
            timeoutNanoseconds: 30_000_000_000
        )
        let runtime = try #require(
            SimulatorRuntimeCatalogParser()
                .parse(Data(runtimes.standardOutput.utf8))
                .first { $0.identifier == identifier }
        )
        return try RuntimeLaunchdInventory.scan(
            runtimeRoot: runtime.rootURL,
            runtimeBuild: runtime.build
        )
    }
}


@Suite(
    "Simulator slim cold boot live (boots and shuts down a device)",
    .enabled(if: liveSlimBootUDID != nil),
    .serialized
)
struct SimulatorSlimColdBootLiveTests {
    @Test("A cold boot comes up slim, undoes itself, and leaves the store stock", .timeLimit(.minutes(10)))
    func coldBootsSlimAndLeavesNothing() async throws {
        let udid = try #require(liveSlimBootUDID)
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: udid)
        let executor = SubprocessCommandExecutor()
        let dataDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("trail-slim-live-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dataDirectory) }

        let configuration = IOSSimulatorConfiguration(
            dataDirectory: dataDirectory
        )
        let adapter = IOSSimulatorAdapter(
            configuration: configuration,
            commandExecutor: executor,
            profileConfiguration: StaticSimulatorProfileConfiguration(
                SimulatorProfileConfig(isSlimEnabled: true)
            )
        )

        let watch = HostLoadWatch()
        let sampling = Task { await watch.run(udid: udid) }
        let clock = ContinuousClock()
        let elapsed = try await clock.measure {
            _ = try await adapter.startDevice(deviceID)
        }
        let state = try #require(await adapter.simulatorProfileState(deviceID))
        let settled = LaunchdSimProcessSampler().sample(udid: udid)
        sampling.cancel()
        let peak = await watch.peak()

        let profile = "condition=\(state.condition.rawValue) disabled=\(state.effectiveDisabled.count)"
        let trouble = "lost=\(state.lost) running-but-disabled=\(state.runningButDisabled)"
        let cost = "processes=\(settled?.processCount ?? -1) footprintMB=\(settled?.physicalFootprintMegabytes ?? -1)"
        let host = "peakLoad=\(peak.load) peakProcesses=\(peak.processes)"
        print("slim cold boot: elapsed=\(elapsed) \(profile) \(trouble) \(cost) \(host)")
        // `undoing` is the same boot one step later: the undo starts as soon as the boot is
        // proved, so either is the right answer by the time the state is read.
        #expect(state.condition == .slim || state.condition == .undoing)
        #expect(state.lost == [])
        #expect(state.runningButDisabled == [])
        #expect(!state.effectiveDisabled.isEmpty)

        // The undo runs in the background; the session stays slim while it does.
        let store = SimulatorOverrideStore(udid: udid)
        let control = SimulatorLaunchdControl(udid: udid, commandExecutor: executor)
        let undo = try await clock.measure {
            await adapter.awaitSlimUndo(deviceID)
            let left = try await control.disabledLabels().intersection(Set(state.desiredDisabled))
            #expect(left == [])
        }
        print("undo: elapsed=\(undo) storeEntries=\(try store.read().count)")

        let afterUndo = LaunchdSimProcessSampler().sample(udid: udid)
        print("still slim after the undo: processes=\(afterUndo?.processCount ?? -1)")
        #expect((afterUndo?.processCount ?? .max) <= (settled?.processCount ?? 0) + 20)

        _ = try await adapter.stopDevice(deviceID)
        let remaining = try store.read().filter(\.value)
        print("store after shutdown: disabledEntries=\(remaining.count)")
        #expect(remaining.isEmpty)
    }
}

/// Watches the host and the guest while a boot runs, for the peak a person feels.
private actor HostLoadWatch {
    private var peakLoad: Double = 0
    private var peakProcesses = 0

    func run(udid: String) async {
        let sampler = LaunchdSimProcessSampler()
        while !Task.isCancelled {
            if let sample = sampler.sample(udid: udid) {
                peakLoad = Swift.max(peakLoad, sample.hostLoadAverage1m)
                peakProcesses = Swift.max(peakProcesses, sample.processCount)
            } else {
                peakLoad = Swift.max(peakLoad, LaunchdSimProcessSampler.hostPressure().loadAverage1m)
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func peak() -> (load: Double, processes: Int) { (peakLoad, peakProcesses) }
}
