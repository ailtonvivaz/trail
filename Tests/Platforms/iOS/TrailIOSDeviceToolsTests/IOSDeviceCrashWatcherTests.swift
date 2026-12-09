import Foundation
import Synchronization
import Testing
import TrailIOSDevice
import TrailRuntime
import TrailTools
@testable import TrailIOSDeviceTools

private let appPath = "/private/var/containers/Bundle/Application/X/Example.app"
private let appExecutable = "file://\(appPath)/Example"

private func crashReport(incident: String, pid: Int, bugType: String = "309") -> Data {
    let header = #"{"bug_type":"\#(bugType)","incident_id":"\#(incident)","timestamp":"2026-11-26 10:00:00.00 -0300"}"#
    let payload = #"""
    {"bug_type":"\#(bugType)","incident":"\#(incident)","pid":\#(pid),"procName":"Example",
     "captureTime":"2026-11-26 10:00:01.00 -0300",
     "bundleInfo":{"CFBundleIdentifier":"com.example.app"},
     "exception":{"type":"EXC_BAD_ACCESS","signal":"SIGSEGV"}}
    """#
    return Data((header + "\n" + payload.replacingOccurrences(of: "\n", with: " ")).utf8)
}

private final class FakeCrashServices: IOSDeviceServices, Sendable {
    private struct State: Sendable {
        var processes: [IOSDeviceProcess] = []
        var installedApps: [IOSDeviceInstalledApp] = []
        var installedAppsFailure: (any Error)?
        var installedAppsReads = 0
        var files: [String: Data] = [:]
        var listCalls = 0
        var processReads = 0
        var pulled: [String] = []
    }

    private let state = Mutex(State())
    let channels = FakeIOSDeviceChannels()

    var processes: [IOSDeviceProcess] {
        get { state.withLock { $0.processes } }
        set { state.withLock { $0.processes = newValue } }
    }

    var installedApps: [IOSDeviceInstalledApp] {
        get { state.withLock { $0.installedApps } }
        set { state.withLock { $0.installedApps = newValue } }
    }

    var installedAppsFailure: (any Error)? {
        get { state.withLock { $0.installedAppsFailure } }
        set { state.withLock { $0.installedAppsFailure = newValue } }
    }

    var installedAppsReads: Int { state.withLock { $0.installedAppsReads } }
    var listCalls: Int { state.withLock { $0.listCalls } }
    var processReads: Int { state.withLock { $0.processReads } }
    var pulled: [String] { state.withLock { $0.pulled } }
    func put(_ name: String, _ data: Data) { state.withLock { $0.files[name] = data } }

    func runningProcesses() async throws -> [IOSDeviceProcess] {
        state.withLock { state in
            state.processReads += 1
            return state.processes
        }
    }

    func openTerminationMonitor(
        pid: UInt32,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        try await channels.openTerminationMonitor(pid: pid, events: events)
    }

    func listFiles(domain: IOSDeviceFileDomain, path: String) async throws -> [String] {
        state.withLock { state in
            state.listCalls += 1
            return state.files.keys.sorted()
        }
    }

    func pullFile(domain: IOSDeviceFileDomain, path: String, to destination: URL) async throws -> Int {
        let data = try state.withLock { state -> Data in
            state.pulled.append(path)
            guard let data = state.files[path] else { throw IOSDeviceServiceFailure.refused("no such file") }
            return data
        }
        try data.write(to: destination)
        return data.count
    }

    func installedApps(includeHidden: Bool) async throws -> [IOSDeviceInstalledApp] {
        try state.withLock { state in
            state.installedAppsReads += 1
            if let failure = state.installedAppsFailure { throw failure }
            return state.installedApps
        }
    }
    func launchApp(bundleIdentifier: String, arguments: [String], environment: [String: String], terminateExisting: Bool) async throws -> IOSDeviceLaunchedProcess { fatalError("unused") }
    func signalProcess(pid: UInt32, signal: IOSDeviceSignal) async throws -> IOSDeviceSignalDelivery { fatalError("unused") }
    func uninstallApp(bundleIdentifier: String) async throws {}
    func installApp(at url: URL) async throws {}
    func appDetails(bundleIdentifier: String) async throws -> IOSDeviceAppDetails { fatalError("unused") }
    func appIcon(bundleIdentifier: String, side: Int) async throws -> IOSDeviceAppIcon { fatalError("unused") }
}

private final class PauseLog: Sendable {
    private let pauses = Mutex<[Duration]>([])
    var all: [Duration] { pauses.withLock { $0 } }
    func record(_ duration: Duration) { pauses.withLock { $0.append(duration) } }
}

private final class FakeClock: Sendable {
    private let current = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    func now() -> Date { current.withLock { $0 } }
    func advance(_ interval: TimeInterval) { current.withLock { $0 = $0.addingTimeInterval(interval) } }
}

struct EventTimeout: Error, CustomStringConvertible {
    let wanted: Int
    let after: Duration
    var description: String { "timed out after \(after) waiting for \(wanted) event(s)" }
}

/// Polls `condition` (a state another task reaches) for at most `timeout`; false when it never held.
private func eventually(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

private struct Harness {
    let services = FakeCrashServices()
    let cursors = MemoryIOSDeviceCrashCursorStore()
    let starts = IOSDeviceProcessStartSignal()
    let clock = FakeClock()
    /// Every pause the watcher asked for, in order.
    let pauses = PauseLog()
    /// On the watcher's clock: an exit is judged "asked for" against the same time it is stamped with.
    let exits: IOSDeviceExpectedExits
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("trail-crash-watcher-tests-\(UUID().uuidString)", isDirectory: true)
    let events: AsyncThrowingStream<CrashEvidence, any Error>
    let watcher: IOSDeviceCrashWatcher

    init(
        firstHistoryLimit: Int = 50,
        underTest: String? = "com.example.app",
        minimumRescanInterval: Duration = .zero,
        applicationChanges: AsyncStream<Void>? = nil,
        selectionChanges: AsyncStream<Void>? = nil,
        selected: (@Sendable () -> String?)? = nil,
        refreshCues: AsyncStream<Void>? = nil,
        inventoryChanges: AsyncStream<Void>? = nil,
        bundlePath: String = appPath
    ) throws {
        let (events, continuation) = AsyncThrowingStream<CrashEvidence, any Error>.makeStream()
        self.events = events
        let clockForExits = clock
        exits = IOSDeviceExpectedExits(now: { clockForExits.now() })
        let app = try InstalledApplication(applicationID: "com.example.app", name: "Example", isSystem: false, bundlePath: bundlePath)
        let services = services
        let clock = clock
        let pauses = pauses
        watcher = IOSDeviceCrashWatcher(
            udid: "00008130-001C",
            services: services,
            expectedExits: exits,
            applications: [app],
            configuration: IOSDeviceCrashConfiguration(
                reportsDirectory: directory,
                cursors: cursors,
                firstHistoryLimit: firstHistoryLimit,
                reportReadDelays: [.zero],
                discoveryDebounce: .zero,
                minimumRescanInterval: minimumRescanInterval
            ),
            continuation: continuation,
            processStarts: starts.subscribe(),
            applicationChanges: applicationChanges,
            selectionChanges: selectionChanges,
            refreshCues: refreshCues,
            inventoryChanges: inventoryChanges,
            selectedApplication: { selected?() ?? underTest },
            now: { clock.now() },
            pause: { duration in pauses.record(duration) }
        )
    }

    /// Waits for `count` events, never longer than `timeout`: a missing event fails the test instead of hanging it.
    func next(_ count: Int, timeout: Duration = .seconds(5)) async throws -> [CrashEvidence] {
        let events = events
        return try await withThrowingTaskGroup(of: [CrashEvidence]?.self) { group in
            group.addTask {
                var received: [CrashEvidence] = []
                for try await evidence in events {
                    received.append(evidence)
                    if received.count == count { break }
                }
                return received
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let received = first else {
                throw EventTimeout(wanted: count, after: timeout)
            }
            return received
        }
    }

    /// What is left once the watch is stopped.
    func remaining() async throws -> [CrashEvidence] {
        await watcher.stop()
        var rest: [CrashEvidence] = []
        for try await evidence in events { rest.append(evidence) }
        return rest
    }
}

@Suite("Physical iOS device crash watcher")
struct IOSDeviceCrashWatcherTests {
    @Test("SIGSEGV is an exit marked fatal, then the report that lands is a live system report")
    func segmentationFault() async throws {
        let harness = try Harness()
        harness.services.processes = [.init(pid: 412, executable: appExecutable)]
        try await harness.watcher.start()
        #expect(harness.services.channels.watchedPids == [412])
        harness.services.put("Example-2026-11-26-100001.ips", crashReport(incident: "AAA", pid: 412))
        harness.services.channels.terminate(pid: 412, signal: 11, coreDump: true)

        let received = try await harness.next(2)
        guard case let .processExited(exit) = received[0] else { Issue.record("Expected processExited"); return }
        #expect(exit.pid == 412)
        #expect(exit.applicationID == "com.example.app")
        #expect(exit.terminatingSignal == 11)
        #expect(exit.coreDumpCreated == true)
        guard case let .systemReport(report, discovery) = received[1] else { Issue.record("Expected a report"); return }
        #expect(report.systemReportID == "AAA")
        #expect(discovery == .live)
    }

    @Test("SIGKILL with no report is a plain exit, not marked fatal")
    func killedWithoutReport() async throws {
        let harness = try Harness()
        harness.services.processes = [.init(pid: 412, executable: appExecutable)]
        try await harness.watcher.start()
        let listsAtStart = harness.services.listCalls
        harness.services.channels.terminate(pid: 412, signal: 9)

        let received = try await harness.next(1)
        guard case let .processExited(exit) = received[0] else { Issue.record("Expected processExited"); return }
        #expect(exit.terminatingSignal == 9)
        // The bounded wait looked once and found nothing new.
        #expect(try await eventually { harness.services.listCalls > listsAtStart })
        #expect(try await harness.remaining().isEmpty)
    }

    @Test("SIGKILL with a new report is the exit and then the crash report")
    func killedWithReport() async throws {
        let harness = try Harness()
        harness.services.processes = [.init(pid: 412, executable: appExecutable)]
        try await harness.watcher.start()
        harness.services.put("Example-2026-11-26-100001.ips", crashReport(incident: "KKK", pid: 412))
        harness.services.channels.terminate(pid: 412, signal: 9)

        let received = try await harness.next(2)
        guard case .processExited = received[0] else { Issue.record("Expected processExited"); return }
        guard case let .systemReport(report, _) = received[1] else { Issue.record("Expected a report"); return }
        #expect(report.systemReportID == "KKK")
    }

    @Test("An exit Trail asked for is no evidence, and no report is looked for")
    func askedExitIsNotACrash() async throws {
        let harness = try Harness()
        harness.services.processes = [.init(pid: 412, executable: appExecutable)]
        try await harness.watcher.start()
        harness.exits.willTerminate("com.example.app")
        let listsBefore = harness.services.listCalls
        harness.services.channels.terminate(pid: 412, signal: 9)
        // Wait for the termination event to be handled and closed before scanning the relaunched pid.
        #expect(try await eventually { harness.services.channels.channels.first?.isClosed == true })

        // The first thing the watch says afterwards is the new process: nothing came before it.
        harness.services.processes = [.init(pid: 500, executable: appExecutable)]
        harness.starts.fire(IOSDeviceProcessStart(applicationID: nil, pid: nil))
        let received = try await harness.next(1)
        guard case let .processStarted(start) = received[0] else { Issue.record("Expected processStarted"); return }
        #expect(start.pid == 500)
        #expect(try await harness.remaining().isEmpty)
        #expect(harness.services.listCalls == listsBefore)
    }

    @Test("A lock change cue re-reads the processes")
    func lockCue() async throws {
        let cues = AsyncStream<Void>.makeStream()
        let harness = try Harness(refreshCues: cues.stream)
        try await harness.watcher.start()
        harness.services.processes = [.init(pid: 800, executable: appExecutable)]
        cues.continuation.yield()
        guard case let .processStarted(start) = try await harness.next(1)[0] else { Issue.record("Expected processStarted"); return }
        #expect(start.pid == 800)
    }

    @Test("Only a fatal signal or a core dump is crash-like")
    func classification() {
        #expect(IOSDeviceCrashWatcher.isCrashLike(.init(pid: 1, terminatingSignal: 11)))
        #expect(IOSDeviceCrashWatcher.isCrashLike(.init(pid: 1, terminatingSignal: 6)))
        #expect(IOSDeviceCrashWatcher.isCrashLike(.init(pid: 1, terminatingSignal: 9, wasCoreDumpCreated: true)))
        #expect(!IOSDeviceCrashWatcher.isCrashLike(.init(pid: 1, terminatingSignal: 9)))
        #expect(!IOSDeviceCrashWatcher.isCrashLike(.init(pid: 1, terminatingSignal: 15)))
        #expect(!IOSDeviceCrashWatcher.isCrashLike(.init(pid: 1, exitCode: 0)))
    }

    @Test("An app that appears after Trail acted is started, then watched")
    func newAppAfterAnAction() async throws {
        let harness = try Harness()
        try await harness.watcher.start()
        #expect(harness.services.channels.watchedPids.isEmpty)
        harness.services.processes = [.init(pid: 700, executable: appExecutable)]
        harness.starts.fire(IOSDeviceProcessStart(applicationID: nil, pid: nil))

        let received = try await harness.next(1)
        guard case let .processStarted(start) = received[0] else { Issue.record("Expected processStarted"); return }
        #expect(start.pid == 700)
        #expect(try await eventually { harness.services.channels.watchedPids == [700] })
        harness.services.channels.terminate(pid: 700, signal: 11)
        guard case let .processExited(exit) = try await harness.next(1)[0] else { Issue.record("Expected processExited"); return }
        #expect(exit.pid == 700)
    }

    @Test("With no event the device's process list is never read again, however long it takes")
    func noReadWithoutAnEvent() async throws {
        let harness = try Harness()
        harness.services.processes = [.init(pid: 412, executable: appExecutable)]
        try await harness.watcher.start()
        let reads = harness.services.processReads
        harness.clock.advance(10 * 60)
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.services.processReads == reads)

        harness.starts.fire(IOSDeviceProcessStart(applicationID: nil, pid: nil))
        #expect(try await eventually { harness.services.processReads == reads + 1 })
    }

    @Test("The 5th process opens no channel")
    func channelCap() async throws {
        let harness = try Harness()
        harness.services.processes = (100..<105).map { .init(pid: UInt32($0), executable: appExecutable) }
        try await harness.watcher.start()
        #expect(harness.services.channels.channels.count == 4)
        #expect(!harness.services.channels.watchedPids.contains(100))
    }

    @Test("An app process that is neither under test nor opened by Trail gets no channel")
    func backgroundAppsAreNotMonitored() async throws {
        let harness = try Harness(underTest: nil)
        harness.services.processes = [.init(pid: 412, executable: appExecutable)]
        try await harness.watcher.start()
        #expect(harness.services.channels.channels.isEmpty)
    }

    @Test("A launch with its pid is started and watched without reading the process list")
    func launchedPidNeedsNoReading() async throws {
        let harness = try Harness(underTest: nil)
        try await harness.watcher.start()
        let reads = harness.services.processReads
        harness.starts.fire(IOSDeviceProcessStart(applicationID: "com.example.app", pid: 600, executable: "Example"))
        guard case let .processStarted(start) = try await harness.next(1)[0] else {
            Issue.record("Expected processStarted"); return
        }
        #expect(start.pid == 600)
        #expect(start.processName == "Example")
        #expect(try await eventually { harness.services.channels.watchedPids == [600] })
        #expect(harness.services.processReads == reads)
    }

    @Test("Selecting an app that already runs gives it a monitor without reading the list")
    func selectionGivesAMonitor() async throws {
        let selection = AsyncStream<Void>.makeStream()
        let chosen = Mutex<String?>(nil)
        let harness = try Harness(underTest: nil, selectionChanges: selection.stream, selected: { chosen.withLock { $0 } })
        harness.services.processes = [.init(pid: 412, executable: appExecutable)]
        try await harness.watcher.start()
        #expect(harness.services.channels.channels.isEmpty)
        let reads = harness.services.processReads
        chosen.withLock { $0 = "com.example.app" }
        selection.continuation.yield()
        #expect(try await eventually { harness.services.channels.watchedPids == [412] })
        #expect(harness.services.processReads == reads)
    }

    @Test("A change of application processes seen in front re-reads the list")
    func applicationChangeRereads() async throws {
        let changes = AsyncStream<Void>.makeStream()
        let harness = try Harness(applicationChanges: changes.stream)
        try await harness.watcher.start()
        harness.services.processes = [.init(pid: 640, executable: appExecutable)]
        changes.continuation.yield()
        guard case let .processStarted(start) = try await harness.next(1)[0] else {
            Issue.record("Expected processStarted"); return
        }
        #expect(start.pid == 640)
    }

    @Test("Two re-readings are at least the minimum interval apart")
    func minimumRescanInterval() async throws {
        let harness = try Harness(minimumRescanInterval: .seconds(15))
        try await harness.watcher.start()
        harness.clock.advance(5)
        harness.services.processes = [.init(pid: 650, executable: appExecutable)]
        harness.starts.fire(IOSDeviceProcessStart(applicationID: nil, pid: nil))
        guard case .processStarted = try await harness.next(1)[0] else {
            Issue.record("Expected processStarted"); return
        }
        // The watch waited the 10 s left of the interval (on its own clock) before reading.
        #expect(harness.pauses.all.contains(.seconds(10)))
    }

    @Test("A percent-encoded process URL matches a bundle path with spaces")
    func percentEncodedExecutable() async throws {
        let harness = try Harness(bundlePath: "/private/var/containers/Bundle/Application/ABC/Trail Sample.app")
        try await harness.watcher.start()
        harness.services.processes = [.init(
            pid: 900,
            executable: "file:///private/var/containers/Bundle/Application/ABC/Trail%20Sample.app/Trail%20Sample"
        )]
        harness.starts.fire(IOSDeviceProcessStart(applicationID: nil, pid: nil))
        guard case let .processStarted(start) = try await harness.next(1)[0] else {
            Issue.record("Expected processStarted"); return
        }
        #expect(start.pid == 900)
        #expect(start.processName == "Trail Sample")
    }

    @Test("At the cap, a process Trail opened takes the slot of the lowest-ranked one")
    func openedByTrailTakesASlotAtTheCap() async throws {
        let harness = try Harness()
        harness.services.processes = (100..<104).map { .init(pid: UInt32($0), executable: appExecutable) }
        try await harness.watcher.start()
        #expect(harness.services.channels.channels.count == 4)

        harness.services.processes.append(.init(pid: 200, executable: appExecutable))
        harness.starts.fire(IOSDeviceProcessStart(applicationID: nil, pid: nil))
        #expect(try await eventually { harness.services.channels.watchedPids.contains(200) })
        #expect(harness.services.channels.channels.count == 5)
        #expect(try await eventually { harness.services.channels.channels.filter(\.isClosed).count == 1 })
    }

    @Test("A channel that drops is reopened once; the second drop is only logged and the watch lives on")
    func droppedChannel() async throws {
        let harness = try Harness()
        harness.services.processes = [.init(pid: 412, executable: appExecutable)]
        try await harness.watcher.start()
        harness.services.channels.drop(pid: 412)
        #expect(try await eventually { harness.services.channels.channels.count == 2 })
        harness.services.channels.drop(pid: 412)
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.services.channels.channels.count == 2)

        // Still alive: a new app is seen.
        harness.services.processes = [.init(pid: 412, executable: appExecutable), .init(pid: 413, executable: appExecutable)]
        harness.starts.fire(IOSDeviceProcessStart(applicationID: nil, pid: nil))
        guard case let .processStarted(start) = try await harness.next(1)[0] else { Issue.record("Expected processStarted"); return }
        #expect(start.pid == 413)
    }

    @Test("Stopping closes every channel")
    func stopClosesChannels() async throws {
        let harness = try Harness()
        harness.services.processes = [.init(pid: 412, executable: appExecutable), .init(pid: 413, executable: appExecutable)]
        try await harness.watcher.start()
        await harness.watcher.stop()
        #expect(try await eventually { harness.services.channels.channels.allSatisfy(\.isClosed) })
    }

    @Test("Processes that were running when the watch began are the baseline, not starts")
    func baselineIsSilent() async throws {
        let harness = try Harness()
        harness.services.processes = [.init(pid: 412, executable: appExecutable)]
        try await harness.watcher.start()
        harness.services.processes = [.init(pid: 412, executable: appExecutable), .init(pid: 9, executable: "/usr/libexec/other")]
        try await harness.watcher.scan()
        #expect(try await harness.remaining().isEmpty)
    }

    @Test("A report that is not a process crash (jetsam) yields nothing")
    func nonCrashReportIsSkipped() async throws {
        let harness = try Harness()
        harness.services.put("JetsamEvent-2026-11-26-100002.ips", crashReport(incident: "BBB", pid: 1, bugType: "298"))
        let reports = try await harness.watcher.emitNewReports(discovery: .live)
        #expect(reports.isEmpty)
    }

    @Test("History reads only names newer than the cursor, oldest first, and moves the cursor")
    func historyUsesTheCursor() async throws {
        let harness = try Harness()
        harness.cursors.save("2026-11-26-100001", udid: "00008130-001C")
        harness.services.put("Example-2026-11-26-100000.ips", crashReport(incident: "OLD", pid: 1))
        harness.services.put("Example-2026-11-26-100001.ips", crashReport(incident: "EDGE", pid: 2))
        harness.services.put("Example-2026-11-26-100005.ips", crashReport(incident: "NEW2", pid: 4))
        harness.services.put("Example-2026-11-26-100003.ips", crashReport(incident: "NEW1", pid: 3))

        let reports = try await harness.watcher.history()
        #expect(harness.services.pulled.sorted() == ["Example-2026-11-26-100003.ips", "Example-2026-11-26-100005.ips"])
        #expect(Set(reports.map(\.systemReportID)) == ["NEW1", "NEW2"])
        #expect(harness.cursors.cursor(udid: "00008130-001C") == "2026-11-26-100005")
    }

    @Test("With no cursor yet, history reads only the newest few")
    func firstHistoryIsBounded() async throws {
        let harness = try Harness(firstHistoryLimit: 2)
        for second in 10...14 {
            harness.services.put("Example-2026-11-26-1000\(second).ips", crashReport(incident: "R\(second)", pid: second))
        }
        let reports = try await harness.watcher.history()
        #expect(Set(reports.map(\.systemReportID)) == ["R13", "R14"])
        #expect(harness.cursors.cursor(udid: "00008130-001C") == "2026-11-26-100014")
    }

    @Test("The stamp of a report name sorts as text")
    func stampOfName() {
        #expect(IOSDeviceCrashWatcher.stamp(of: "Example-2026-11-26-100001.ips") == "2026-11-26-100001")
        #expect(IOSDeviceCrashWatcher.stamp(of: "Example-2026-11-26-100001-extra.ips") == "2026-11-26-100001")
        #expect(IOSDeviceCrashWatcher.stamp(of: "Retired.ips") == nil)
    }

    @Test("An inventory cue reloads installed apps so newly installed or updated bundles are watched")
    func inventoryCueReloadsApps() async throws {
        let inventory = AsyncStream<Void>.makeStream()
        let harness = try Harness(inventoryChanges: inventory.stream)
        try await harness.watcher.start()
        #expect(harness.services.installedAppsReads == 0)

        let updatedPath = "/private/var/containers/Bundle/Application/Z/Example.app"
        let newPath = "/private/var/containers/Bundle/Application/Y/Other.app"
        harness.services.installedApps = [
            IOSDeviceInstalledApp(bundleIdentifier: "com.example.app", name: "Example", path: updatedPath),
            IOSDeviceInstalledApp(bundleIdentifier: "com.example.other", name: "Other", path: newPath),
        ]
        harness.services.processes = [
            .init(pid: 801, executable: "file://\(updatedPath)/Example"),
            .init(pid: 802, executable: "file://\(newPath)/Other"),
        ]
        inventory.continuation.yield()

        let received = try await harness.next(2)
        let startedIDs = Set(received.compactMap { event -> String? in
            guard case let .processStarted(start) = event else { return nil }
            return start.applicationID
        })
        #expect(startedIDs == ["com.example.app", "com.example.other"])
        #expect(harness.services.installedAppsReads == 1)
        // Only the app under test gets a channel; the other app is tracked by the re-readings.
        #expect(try await eventually { Set(harness.services.channels.watchedPids) == [801] })
    }

    @Test("When reloading apps fails on an inventory cue, the watcher keeps scanning with known apps")
    func inventoryRefreshFailureIsBestEffort() async throws {
        let inventory = AsyncStream<Void>.makeStream()
        let harness = try Harness(inventoryChanges: inventory.stream)
        try await harness.watcher.start()
        harness.services.installedAppsFailure = IOSDeviceServiceFailure.timeout("installd busy")
        harness.services.processes = [.init(pid: 803, executable: appExecutable)]
        inventory.continuation.yield()

        guard case let .processStarted(start) = try await harness.next(1)[0] else {
            Issue.record("Expected processStarted")
            return
        }
        #expect(start.pid == 803)
        #expect(start.applicationID == "com.example.app")
        #expect(harness.services.installedAppsReads == 1)
    }

    @Test("When applicationInventoryChanges is unavailable, borrowing tools falls back to lock cues")
    func unavailableInventorySignalFallsBackToLockCues() async throws {
        let locks = AsyncStream<Void>.makeStream()
        let services = FakeCrashServices()
        let connection = FailingInventoryCrashConnection(services: services, lockStream: locks.stream)
        let deviceID = try DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008130-001C")
        let tools = try await IOSDeviceToolsProvider.borrowTools(from: connection, deviceID: deviceID)
        #expect(tools.inventoryChanges == nil)

        let (events, continuation) = AsyncThrowingStream<CrashEvidence, any Error>.makeStream()
        let app = try InstalledApplication(applicationID: "com.example.app", name: "Example", isSystem: false, bundlePath: appPath)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-crash-fallback-\(UUID().uuidString)", isDirectory: true)
        let watcher = IOSDeviceCrashWatcher(
            udid: deviceID.nativeIdentifier,
            services: tools.services,
            expectedExits: tools.exits,
            applications: [app],
            configuration: IOSDeviceCrashConfiguration(
                reportsDirectory: directory,
                cursors: MemoryIOSDeviceCrashCursorStore(),
                reportReadDelays: [.zero],
                discoveryDebounce: .zero
            ),
            continuation: continuation,
            processStarts: tools.processStarts,
            applicationChanges: tools.applicationChanges,
            refreshCues: tools.lockChanges,
            inventoryChanges: tools.inventoryChanges,
            selectedApplication: tools.selectedApplication,
            pause: { _ in }
        )
        try await watcher.start()
        services.processes = [.init(pid: 805, executable: appExecutable)]
        locks.continuation.yield()

        var started: CrashProcessStart?
        for try await event in events {
            if case let .processStarted(value) = event {
                started = value
                break
            }
        }
        await watcher.stop()
        #expect(started?.pid == 805)
        #expect(started?.applicationID == "com.example.app")
    }
}

private struct FailingInventoryCrashConnection: IOSDeviceCrashConnection {
    let services: FakeCrashServices
    let lockStream: AsyncStream<Void>
    let expectedExits = IOSDeviceExpectedExits()

    func deviceServices() throws -> any IOSDeviceServices { services }
    func deviceLockChanges() async throws -> AsyncStream<Void> { lockStream }
    func applicationInventoryChanges() async throws -> AsyncStream<Void> {
        throw TrailError(code: .capabilityUnavailable, message: "No inventory channel.")
    }
}
