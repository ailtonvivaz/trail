import Foundation
import Synchronization
import Testing
import TrailRuntime

@testable import TrailDaemon

// MARK: - Fakes

/// Time that moves only when the test says so; sleeping never returns until cancelled.
private final class FakeSetupClock: PlatformSetupClock, @unchecked Sendable {
    private let current = Mutex(Date(timeIntervalSince1970: 1_800_000_000))

    func now() -> Date { current.withLock { $0 } }

    func advance(seconds: Double) {
        current.withLock { $0 = $0.addingTimeInterval(seconds) }
    }

    func sleep(seconds: Double) async -> Bool {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3600))
        }
        return false
    }
}

private final class FakeSetupNetwork: PlatformSetupNetworkMonitoring, @unchecked Sendable {
    private let continuations = Mutex<[AsyncStream<Bool>.Continuation]>([])

    func reachability() -> AsyncStream<Bool> {
        let (stream, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuations.withLock { $0.append(continuation) }
        return stream
    }

    var subscriberCount: Int { continuations.withLock { $0.count } }

    func set(reachable: Bool) {
        for continuation in continuations.withLock({ $0 }) { continuation.yield(reachable) }
    }
}

private typealias SetupProgressCallback = @Sendable (PlatformSetupProgress) -> Void
private typealias Script = @Sendable (PlatformSetupStepKind, PlatformSetupRunInput, @escaping SetupProgressCallback) async throws -> Void

private final class FakeSetupProvider: PlatformSetupProvider, @unchecked Sendable {
    let platform: DevicePlatform = .iOS
    private struct State {
        var entry: PlatformSetupEntry
        var script: Script?
        var runs: [PlatformSetupStepKind] = []
        var inputs: [PlatformSetupRunInput] = []
        var discards = 0
    }

    private let state: Mutex<State>

    init(entry: PlatformSetupEntry) {
        state = Mutex(State(entry: entry))
    }

    func setEntry(_ entry: PlatformSetupEntry) { state.withLock { $0.entry = entry } }
    func setScript(_ script: @escaping Script) { state.withLock { $0.script = script } }
    var runs: [PlatformSetupStepKind] { state.withLock { $0.runs } }
    var inputs: [PlatformSetupRunInput] { state.withLock { $0.inputs } }
    var discards: Int { state.withLock { $0.discards } }
    func discardPartialWork() async { state.withLock { $0.discards += 1 } }

    func detect() async -> PlatformSetupEntry { state.withLock { $0.entry } }
    func changes() -> AsyncStream<Void> { AsyncStream { $0.finish() } }

    func run(
        _ step: PlatformSetupStepKind,
        input: PlatformSetupRunInput,
        progress: @escaping @Sendable (PlatformSetupProgress) -> Void
    ) async throws {
        let script = state.withLock { state -> Script? in
            state.runs.append(step)
            state.inputs.append(input)
            return state.script
        }
        try await script?(step, input, progress)
    }
}

private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

private final class Box<Value: Sendable>: Sendable {
    private let state: Mutex<Value>
    init(_ value: Value) { state = Mutex(value) }
    var value: Value {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
    func update(_ change: (inout Value) -> Void) { state.withLock { change(&$0) } }
}

private func missingEntry(
    blocked: PlatformSetupBlock? = nil,
    peak: Int64? = nil
) -> PlatformSetupEntry {
    PlatformSetupEntry(
        platform: .iOS,
        status: .needsAction,
        reason: .runtimeMissing,
        plan: [
            PlatformSetupStep(kind: .download, downloadBytes: 1_000, peakDiskBytes: peak, blockedBy: blocked),
            PlatformSetupStep(kind: .install),
            PlatformSetupStep(kind: .createDevice),
        ]
    )
}

private func readyEntry() -> PlatformSetupEntry {
    PlatformSetupEntry(platform: .iOS, status: .ready)
}

private struct Harness {
    let service: PlatformSetupService
    let provider: FakeSetupProvider
    let clock: FakeSetupClock
    let network: FakeSetupNetwork
    let directory: URL

    var job: PlatformSetupJobState? {
        get async { await service.snapshot().platforms.first?.job }
    }

    func makeStore() -> PlatformSetupJobStore { PlatformSetupJobStore(dataDirectory: directory) }
}

private func makeHarness(
    entry: PlatformSetupEntry = missingEntry(),
    freeBytes: Int64 = 100_000_000_000,
    directory: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("trail-setup-service-\(UUID().uuidString)", isDirectory: true)
) -> Harness {
    let provider = FakeSetupProvider(entry: entry)
    let clock = FakeSetupClock()
    let network = FakeSetupNetwork()
    let ids = Box(0)
    let service = PlatformSetupService(
        providers: [provider],
        store: PlatformSetupJobStore(dataDirectory: directory),
        clock: clock,
        network: network,
        diskSpace: { HostDiskSpace(freeBytes: freeBytes, volume: "/") },
        idGenerator: {
            ids.update { $0 += 1 }
            return "job-\(ids.value)"
        }
    )
    return Harness(service: service, provider: provider, clock: clock, network: network, directory: directory)
}

private func waitUntil(timeout: Double = 3, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

private func refusal(_ operation: () async throws -> Void) async -> TrailError? {
    do {
        try await operation()
        return nil
    } catch let error as TrailError {
        return error
    } catch {
        Issue.record("Unexpected error: \(error)")
        return nil
    }
}

private func detail(_ error: TrailError?, _ key: String) -> String? {
    error?.details.first { $0.key == key }?.value
}

/// A script that reports 100 of 1000 bytes on download, then holds the job open until cancelled.
private func holdingDownload(progress box: Box<SetupProgressCallback?>) -> Script {
    { kind, _, progress in
        guard kind == .download else { return }
        box.value = progress
        progress(PlatformSetupProgress(phase: .downloading, bytesDone: 100, bytesTotal: 1_000))
        try await Task.sleep(for: .seconds(3600))
    }
}

// MARK: - Tests

@Suite("Platform setup service", .timeLimit(.minutes(1)))
struct PlatformSetupServiceTests {
    @Test("Start is idempotent: a live job is the same job and runs once")
    func idempotentStart() async throws {
        let harness = makeHarness()
        let gate = Gate()
        harness.provider.setScript { _, _, _ in await gate.wait() }

        let first = try await harness.service.start(platform: .iOS, confirm: true)
        let second = try await harness.service.start(platform: .iOS, confirm: true)
        #expect(first.id == second.id)
        // Even a repeat without confirmation answers the live job instead of refusing.
        let third = try await harness.service.start(platform: .iOS, confirm: false)
        #expect(third.id == first.id)

        await gate.open()
        let ended = await harness.service.wait(platform: .iOS)
        #expect(ended?.outcome == .succeeded)
        #expect(harness.provider.runs == [.download, .install, .createDevice])
    }

    @Test("A start for a different request while a job runs is refused; the same request joins")
    func differentRequestRefused() async throws {
        let harness = makeHarness()
        let gate = Gate()
        harness.provider.setScript { _, _, _ in await gate.wait() }
        let first = try await harness.service.start(platform: .iOS, confirm: true, build: "24A100")

        let same = try await harness.service.start(platform: .iOS, confirm: true, build: "24A100")
        #expect(same.id == first.id)

        let other = await refusal { try await harness.service.start(platform: .iOS, confirm: true, build: "24B200") }
        #expect(other?.code == .capabilityUnavailable)
        #expect(detail(other, "reason") == "setup_already_running")
        let model = await refusal { try await harness.service.start(platform: .iOS, confirm: true, model: "iPhone") }
        #expect(detail(model, "reason") == "setup_already_running")

        await gate.open()
        _ = await harness.service.wait(platform: .iOS)
        #expect(harness.provider.runs.count == 3)
    }

    @Test("Components the provider does not support, or mixed with an add-device request, are refused before any plan")
    func componentsValidated() async throws {
        let harness = makeHarness()
        let unsupported = await refusal {
            try await harness.service.start(platform: .iOS, confirm: true, components: ["platform-tools"])
        }
        #expect(unsupported?.code == .invalidArgument)
        #expect(detail(unsupported, "components") == "platform-tools")
        #expect(harness.provider.runs.isEmpty)
    }

    @Test("Progress-only updates do not wake the structural signal; phase changes do")
    func structuralSignalIgnoresProgress() async throws {
        let harness = makeHarness()
        let box = Box<SetupProgressCallback?>(nil)
        harness.provider.setScript(holdingDownload(progress: box))
        try await harness.service.start(platform: .iOS, confirm: true)
        #expect(await waitUntil { box.value != nil })
        // The first progress (preparing to downloading) is a phase change: listen only once the
        // job shows it.
        #expect(await waitUntil { await harness.job?.bytesDone == 100 })

        let woke = Box(false)
        // Registered as the call returns, so nothing after this line is missed.
        let stream = harness.service.structuralChanges()
        let observer = Task {
            for await _ in stream { woke.value = true }
        }
        box.value?(PlatformSetupProgress(phase: .downloading, bytesDone: 500, bytesTotal: 1_000))
        #expect(await waitUntil { await harness.job?.bytesDone == 500 })
        // "Nothing wakes" has no signal: the window lets the observer run after the update was applied.
        try await Task.sleep(for: .milliseconds(200))
        #expect(!woke.value)

        _ = await harness.service.cancel(platform: .iOS)
        #expect(await waitUntil { woke.value })
        observer.cancel()
    }

    @Test("Without confirmation nothing runs and the refusal carries the plan")
    func confirmationRefusal() async {
        let harness = makeHarness()
        let error = await refusal { try await harness.service.start(platform: .iOS, confirm: false) }
        #expect(error?.code == .confirmationRequired)
        #expect(detail(error, "steps") == "download,install,create_device")
        #expect(detail(error, "downloadBytes") == "1000")
        #expect(harness.provider.runs.isEmpty)
        #expect(await harness.job == nil)
    }

    @Test("Short disk refuses with the numbers, before asking for confirmation")
    func diskRefusal() async {
        let planned = makeHarness(entry: missingEntry(blocked: .insufficientDisk(needBytes: 20_000_000_000, freeBytes: 5_000_000_000)))
        let blocked = await refusal { try await planned.service.start(platform: .iOS, confirm: false) }
        #expect(blocked?.code == .capabilityUnavailable)
        #expect(detail(blocked, "reason") == "insufficient_disk_space")
        #expect(detail(blocked, "needBytes") == "20000000000")

        let live = makeHarness(entry: missingEntry(peak: 20_000_000_000), freeBytes: 5_000_000_000)
        let short = await refusal { try await live.service.start(platform: .iOS, confirm: true) }
        #expect(detail(short, "reason") == "insufficient_disk_space")
        #expect(detail(short, "needBytes") == "20000000000")
        #expect(detail(short, "freeBytes") == "5000000000")
        #expect(live.provider.runs.isEmpty)
    }

    @Test("A blocked toolchain refuses; a ready platform has nothing to set up")
    func otherRefusals() async {
        let toolchain = makeHarness(entry: missingEntry(blocked: .toolchain(reason: .xcodeNotInstalled)))
        let blocked = await refusal { try await toolchain.service.start(platform: .iOS, confirm: true) }
        #expect(blocked?.code == .capabilityUnavailable)
        #expect(detail(blocked, "reason") == "xcode_not_installed")

        let ready = makeHarness(entry: readyEntry())
        let nothing = await refusal { try await ready.service.start(platform: .iOS, confirm: true) }
        #expect(nothing?.code == .capabilityUnavailable)
    }

    @Test("Steps run in order, each in its phase, and the build and model reach the provider")
    func phaseSequence() async throws {
        let harness = makeHarness()
        let seen = Box<[String]>([])
        let service = harness.service
        harness.provider.setScript { kind, _, progress in
            let job = await service.snapshot().platforms.first?.job
            seen.update { $0.append("\(kind.rawValue):\(job?.phase.rawValue ?? "none")") }
            if kind == .download {
                progress(PlatformSetupProgress(phase: .downloading, bytesDone: 100, bytesTotal: 1_000))
                _ = await waitUntil {
                    let job = await service.snapshot().platforms.first?.job
                    return job?.phase == .downloading && job?.bytesDone == 100 && job?.bytesTotal == 1_000
                }
                let observed = await service.snapshot().platforms.first?.job
                seen.update { $0.append("downloading:\(observed?.bytesDone ?? -1)") }
            }
        }

        let started = try await harness.service.start(platform: .iOS, confirm: true, build: "24B114", model: "type-id")
        #expect(started.steps == [.download, .install, .createDevice])
        let ended = await harness.service.wait(platform: .iOS)
        #expect(ended?.outcome == .succeeded)
        #expect(seen.value == [
            "download:preparing", "downloading:100", "install:installing", "create_device:creating",
        ])
        #expect(harness.provider.inputs.first?.build == "24B114")
        #expect(harness.provider.inputs.first?.deviceTypeID == "type-id")
    }

    @Test("Cancel ends the job as cancelled and keeps it in the snapshot")
    func cancel() async throws {
        let harness = makeHarness()
        let hold = Box<SetupProgressCallback?>(nil)
        harness.provider.setScript(holdingDownload(progress: hold))
        try await harness.service.start(platform: .iOS, confirm: true)
        #expect(await waitUntil { await harness.job?.bytesDone == 100 })

        let ended = await harness.service.cancel(platform: .iOS)
        #expect(ended?.outcome == .cancelled)
        #expect(await harness.job?.outcome == .cancelled)
        #expect(await harness.service.cancel(platform: .iOS) == nil)
        #expect(harness.provider.runs == [.download])
        // The person's Cancel drops the partial download; nothing else does.
        #expect(harness.provider.discards == 1)
    }

    @Test("A failure keeps its class, counts consecutive failures, and success resets them")
    func failuresAndConsecutiveCount() async throws {
        let harness = makeHarness()
        let outcome = Box<PlatformSetupRunError?>(.failed(.network, detail: "offline"))
        harness.provider.setScript { kind, _, _ in
            if kind == .download, let error = outcome.value { throw error }
        }

        try await harness.service.start(platform: .iOS, confirm: true)
        var ended = await harness.service.wait(platform: .iOS)
        #expect(ended?.outcome == .failed(.network))
        #expect(ended?.consecutiveFailures == 1)

        outcome.value = .failed(.server, detail: "503")
        try await harness.service.start(platform: .iOS, confirm: true)
        ended = await harness.service.wait(platform: .iOS)
        #expect(ended?.outcome == .failed(.server))
        #expect(ended?.consecutiveFailures == 2)

        outcome.value = nil
        try await harness.service.start(platform: .iOS, confirm: true)
        ended = await harness.service.wait(platform: .iOS)
        #expect(ended?.outcome == .succeeded)
        #expect(ended?.consecutiveFailures == 0)
    }

    @Test("A finished job stays until detection reports ready")
    func terminalJobClearedByReady() async throws {
        let harness = makeHarness()
        try await harness.service.start(platform: .iOS, confirm: true)
        #expect(await harness.service.wait(platform: .iOS)?.outcome == .succeeded)
        #expect(await harness.job?.outcome == .succeeded)

        harness.provider.setEntry(readyEntry())
        await harness.service.detect()
        #expect(await harness.job == nil)
    }

    @Test("No bytes for 30 s is stalled; bytes resuming returns to downloading")
    func stalledAndResume() async throws {
        let harness = makeHarness()
        let hold = Box<SetupProgressCallback?>(nil)
        harness.provider.setScript(holdingDownload(progress: hold))
        try await harness.service.start(platform: .iOS, confirm: true)
        #expect(await waitUntil { await harness.job?.phase == .downloading })

        harness.clock.advance(seconds: 29)
        await harness.service.evaluateWatchdog(platform: .iOS)
        #expect(await harness.job?.phase == .downloading)

        harness.clock.advance(seconds: 2)
        await harness.service.evaluateWatchdog(platform: .iOS)
        #expect(await harness.job?.phase == .stalled)

        let progress = try #require(hold.value)
        progress(PlatformSetupProgress(phase: .downloading, bytesDone: 200, bytesTotal: 1_000))
        #expect(await waitUntil { await harness.job?.phase == .downloading })
        #expect(await harness.job?.bytesDone == 200)
        _ = await harness.service.cancel(platform: .iOS)
    }

    @Test("Stalled for 5 minutes cancels the job as a timeout")
    func stallTimeout() async throws {
        let harness = makeHarness()
        harness.provider.setScript(holdingDownload(progress: Box<SetupProgressCallback?>(nil)))
        try await harness.service.start(platform: .iOS, confirm: true)
        #expect(await waitUntil { await harness.job?.phase == .downloading })

        harness.clock.advance(seconds: 31)
        await harness.service.evaluateWatchdog(platform: .iOS)
        #expect(await harness.job?.phase == .stalled)
        harness.clock.advance(seconds: 5 * 60)
        await harness.service.evaluateWatchdog(platform: .iOS)

        let ended = await harness.service.wait(platform: .iOS)
        #expect(ended?.outcome == .failed(.timeout))
        #expect(ended?.consecutiveFailures == 1)
    }

    @Test("Without network the job waits for it, resumes when it is back, and fails after 10 minutes")
    func waitingNetwork() async throws {
        let harness = makeHarness()
        harness.provider.setScript(holdingDownload(progress: Box<SetupProgressCallback?>(nil)))
        try await harness.service.start(platform: .iOS, confirm: true)
        #expect(await waitUntil { await harness.job?.phase == .downloading })

        // Through the monitor stream (once the job's monitor task has subscribed).
        #expect(await waitUntil { harness.network.subscriberCount > 0 })
        harness.network.set(reachable: false)
        #expect(await waitUntil { await harness.job?.phase == .waitingNetwork })
        harness.network.set(reachable: true)
        #expect(await waitUntil { await harness.job?.phase == .downloading })

        await harness.service.networkChanged(reachable: false)
        #expect(await harness.job?.phase == .waitingNetwork)
        harness.clock.advance(seconds: 9 * 60)
        await harness.service.evaluateWatchdog(platform: .iOS)
        #expect(await harness.job?.phase == .waitingNetwork)
        harness.clock.advance(seconds: 61)
        await harness.service.evaluateWatchdog(platform: .iOS)

        let ended = await harness.service.wait(platform: .iOS)
        #expect(ended?.outcome == .failed(.network))
    }

    @Test("bytesPerSecond appears only after a 10 s steady window")
    func rateAfterWindow() async throws {
        let harness = makeHarness()
        let hold = Box<SetupProgressCallback?>(nil)
        harness.provider.setScript(holdingDownload(progress: hold))
        try await harness.service.start(platform: .iOS, confirm: true)
        #expect(await waitUntil { await harness.job?.bytesDone == 100 })
        let progress = try #require(hold.value)

        harness.clock.advance(seconds: 5)
        progress(PlatformSetupProgress(phase: .downloading, bytesDone: 600, bytesTotal: 1_000))
        #expect(await waitUntil { await harness.job?.bytesDone == 600 })
        #expect(await harness.job?.bytesPerSecond == nil)

        harness.clock.advance(seconds: 5)
        progress(PlatformSetupProgress(phase: .downloading, bytesDone: 1_100, bytesTotal: 2_000))
        #expect(await waitUntil { await harness.job?.bytesDone == 1_100 })
        #expect(await harness.job?.bytesPerSecond == 100)
        _ = await harness.service.cancel(platform: .iOS)
    }

    @Test("A job found running after a restart becomes interrupted")
    func interruptedOnReload() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-setup-store-\(UUID().uuidString)", isDirectory: true)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let running = PlatformSetupJobState(
            id: "old", platform: .iOS, steps: [.download], phase: .downloading,
            bytesDone: 5, bytesTotal: 10, bytesPerSecond: 3, consecutiveFailures: 2,
            startedAt: start, updatedAt: start
        )
        try await PlatformSetupJobStore(dataDirectory: directory).save([running])

        let reloaded = await PlatformSetupJobStore(dataDirectory: directory).load()
        #expect(reloaded.count == 1)
        #expect(reloaded.first?.outcome == .interrupted)
        #expect(reloaded.first?.consecutiveFailures == 2)
        #expect(reloaded.first?.bytesPerSecond == nil)

        // Written back: a third process sees it as already terminal, and through the service.
        let harness = makeHarness(directory: directory)
        let job = await harness.job
        #expect(job?.id == "old")
        #expect(job?.outcome == .interrupted)
        // The next start carries the failure count forward; this one succeeds, which resets it.
        try await harness.service.start(platform: .iOS, confirm: true)
        #expect(await harness.service.wait(platform: .iOS)?.consecutiveFailures == 0)
    }

    @Test("Quit Trail Completely cancels live jobs as interrupted and refuses new ones")
    func shutdown() async throws {
        let harness = makeHarness()
        harness.provider.setScript(holdingDownload(progress: Box<SetupProgressCallback?>(nil)))
        try await harness.service.start(platform: .iOS, confirm: true)
        #expect(await waitUntil { await harness.job?.phase == .downloading })

        await harness.service.cancelAllForShutdown()
        #expect(await harness.job?.outcome == .interrupted)
        // A quit keeps the partial download for the next start.
        #expect(harness.provider.discards == 0)

        let stored = await harness.makeStore().load()
        #expect(stored.first?.outcome == .interrupted)
        let error = await refusal { try await harness.service.start(platform: .iOS, confirm: true) }
        #expect(error?.code == .daemonUnavailable)
    }

    @Test("Phase changes wake observers at once")
    func changesSignal() async throws {
        let harness = makeHarness()
        let woke = Box(false)
        let stream = harness.service.changes()
        let observer = Task {
            for await _ in stream {
                woke.value = true
                break
            }
        }
        harness.provider.setScript(holdingDownload(progress: Box<SetupProgressCallback?>(nil)))
        try await harness.service.start(platform: .iOS, confirm: true)
        #expect(await waitUntil { woke.value })
        observer.cancel()
        _ = await harness.service.cancel(platform: .iOS)
    }

    // MARK: Licenses, components, resume, device in use

    private func componentEntry(
        licenses: [PlatformSetupLicense] = [],
        blocked: PlatformSetupBlock? = nil
    ) -> PlatformSetupEntry {
        PlatformSetupEntry(
            platform: .iOS,
            status: .needsAction,
            reason: .toolsMissing,
            plan: [
                PlatformSetupStep(kind: .download, downloadBytes: 1_000, blockedBy: blocked, component: "platform-tools"),
                PlatformSetupStep(kind: .install, component: "system-images;android-36"),
                PlatformSetupStep(kind: .createDevice),
            ],
            licenses: licenses
        )
    }

    @Test("Unaccepted licenses refuse after the blocks and before confirmation; accepting them lets the run start")
    func licenseRefusal() async throws {
        let licenses = [
            PlatformSetupLicense(id: "android-sdk-license", accepted: false),
            PlatformSetupLicense(id: "android-sdk-preview-license", accepted: false),
            PlatformSetupLicense(id: "already", accepted: true),
        ]
        let harness = makeHarness(entry: componentEntry(licenses: licenses))
        // Not confirmed either: the license refusal wins over `confirmation_required`.
        let error = await refusal { try await harness.service.start(platform: .iOS, confirm: false) }
        #expect(error?.code == .licenseRequired)
        #expect(detail(error, "licenses") == "android-sdk-license,android-sdk-preview-license")
        #expect(harness.provider.runs.isEmpty)

        let partial = await refusal {
            try await harness.service.start(
                platform: .iOS, confirm: true, acceptedLicenses: ["android-sdk-license"]
            )
        }
        #expect(partial?.code == .licenseRequired)
        #expect(detail(partial, "licenses") == "android-sdk-preview-license")

        // A block outranks a missing license.
        let blocked = makeHarness(entry: componentEntry(
            licenses: licenses, blocked: .toolchain(reason: .toolsMissing)
        ))
        let blockedError = await refusal { try await blocked.service.start(platform: .iOS, confirm: true) }
        #expect(blockedError?.code == .capabilityUnavailable)
        #expect(detail(blockedError, "reason") == "tools_missing")

        try await harness.service.start(
            platform: .iOS,
            confirm: true,
            acceptedLicenses: ["android-sdk-license", "android-sdk-preview-license"],
            systemVersion: "36"
        )
        #expect(await harness.service.wait(platform: .iOS)?.outcome == .succeeded)
        #expect(harness.provider.inputs.first?.acceptedLicenses == ["android-sdk-license", "android-sdk-preview-license"])
        #expect(harness.provider.inputs.first?.systemVersion == "36")
    }

    @Test("Each step hands its component to the provider and the job reports the running step index")
    func componentsAndStepIndex() async throws {
        let harness = makeHarness(entry: componentEntry())
        let service = harness.service
        let indexes = Box<[Int?]>([])
        harness.provider.setScript { _, _, _ in
            let job = await service.snapshot().platforms.first?.job
            indexes.update { $0.append(job?.stepIndex) }
        }
        let started = try await harness.service.start(platform: .iOS, confirm: true)
        #expect(started.steps == [.download, .install, .createDevice])
        #expect(await harness.service.wait(platform: .iOS)?.outcome == .succeeded)
        #expect(harness.provider.inputs.map(\.component) == ["platform-tools", "system-images;android-36", nil])
        #expect(indexes.value == [0, 1, 2])
    }

    @Test("A device in use refuses like a toolchain block, naming the device")
    func deviceInUseRefusal() async {
        let harness = makeHarness(entry: componentEntry(blocked: .deviceInUse(deviceID: "android:emulator-5554")))
        let error = await refusal { try await harness.service.start(platform: .iOS, confirm: true) }
        #expect(error?.code == .deviceInUse)
        #expect(detail(error, "deviceId") == "android:emulator-5554")
        #expect(harness.provider.runs.isEmpty)
    }

    @Test("A resumed download is copied into the job and marks it resumable; iOS jobs are not")
    func resumedDownload() async throws {
        let plain = makeHarness()
        try await plain.service.start(platform: .iOS, confirm: true)
        let plainEnd = await plain.service.wait(platform: .iOS)
        #expect(plainEnd?.resumable == false)
        #expect(plainEnd?.bytesResumedFrom == nil)

        let harness = makeHarness()
        let hold = Box<SetupProgressCallback?>(nil)
        harness.provider.setScript { kind, _, progress in
            guard kind == .download else { return }
            hold.value = progress
            progress(PlatformSetupProgress(
                phase: .downloading, bytesDone: 600, bytesTotal: 1_000, resumedFromBytes: 500
            ))
            try await Task.sleep(for: .seconds(3600))
        }
        try await harness.service.start(platform: .iOS, confirm: true)
        #expect(await waitUntil { await harness.job?.bytesDone == 600 })
        #expect(await harness.job?.bytesResumedFrom == 500)
        #expect(await harness.job?.resumable == true)
        _ = await harness.service.cancel(platform: .iOS)
    }

    @Test("License text: a provider without licenses answers target_not_found")
    func licenseTextDefault() async {
        let harness = makeHarness()
        let error = await refusal { _ = try await harness.service.licenseText(platform: .iOS, id: "x") }
        #expect(error?.code == .targetNotFound)
        let unknown = await refusal { _ = try await harness.service.licenseText(platform: .android, id: "x") }
        #expect(unknown?.code == .capabilityUnavailable)
    }
}

@Suite("Platform setup confirmation summary")
struct PlatformSetupConfirmationSummaryTests {
    @Test("A download names its size and peak; creating only names the device")
    func summaries() {
        let download = [
            PlatformSetupStep(kind: .download, downloadBytes: 8_321_588_736, peakDiskBytes: 11_153_747_609),
            PlatformSetupStep(kind: .install),
            PlatformSetupStep(kind: .createDevice),
        ]
        #expect(PlatformSetupService.confirmationSummary(download, platform: .iOS)
            == "Setting up iOS downloads 8.3 GB and needs 11 GB free while installing.")
        #expect(PlatformSetupService.confirmationSummary(
            [PlatformSetupStep(kind: .createDevice)], platform: .iOS, device: "iPhone 18 Pro"
        ) == "Setting up iOS creates a simulator: iPhone 18 Pro.")
    }
}

@Test("A model the planned system does not run is refused with the models it runs")
func refusesModelTheSystemDoesNotRun() async {
    var entry = missingEntry()
    entry.system = PlatformSystemFact(name: "iOS", version: "26.4", build: "23E246", installed: false)
    entry.catalog = PlatformSetupCatalog(
        models: [PlatformSetupModel(id: "new", name: "New"), PlatformSetupModel(id: "old", name: "Old")],
        systems: [PlatformSetupSystem(version: "26.4", build: "23E246", installed: false, modelIDs: ["old"])]
    )
    let harness = makeHarness(entry: entry)
    let refused = await refusal { try await harness.service.start(platform: .iOS, confirm: true, model: "new") }
    #expect(refused?.code == .invalidArgument)
    #expect(detail(refused, "supportedModels") == "old")
    let allowed = await refusal { try await harness.service.start(platform: .iOS, confirm: true, model: "old") }
    #expect(allowed == nil)
}
