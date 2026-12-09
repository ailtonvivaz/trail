import Foundation
import TrailIOSDevice
import TrailIOSShared
import TrailLogging
import TrailRuntime
import TrailTools

/// Watches one physical iPhone for crashes (design D). Reads only; controls nothing on the device. Nothing here
/// polls: every reading of the device is the answer to an event.
///
/// - Exit: one `monitorprocesstermination` channel per watched app process: only the app under test and the apps
///   Trail opened, at most `maximumMonitoredProcesses` (4), pushed once when the process ends.
///   Any other app process is tracked by the re-readings, and its exit (seen as a gap in the list) still looks for
///   the report. The status rides on the
///   exit (`terminatingSignal`, `coreDumpCreated`; P-c's `isCrashLike` says if it is fatal), and `SIGKILL`/`SIGTERM`
///   with no report stays a plain exit. What
///   Trail asked for (`IOSDeviceExpectedExits`) is never evidence.
/// - Entry: a launch or activation of Trail hands its pid straight over (`IOSDeviceProcessStartSignal`): tracked and
///   watched with no reading. Otherwise a new process shows up only in a re-reading of `listprocesses`, done on
///   events: the start, a URL or a launch with no pid, a change of the application processes the foreground reading
///   saw (`applicationChanges`: an app a tap opened), the end of any watched process, `refresh()` for lock/unlock
///   cues (`refreshCues`), and `inventoryChanges` (reloads `installedApps` before scanning so newly installed or
///   updated bundles match). Input alone never re-reads. Events within `discoveryDebounce`
///   share one reading, and two re-readings are at least `minimumRescanInterval` apart (the trailing one waits).
///   A new process is `processStarted`, so a relaunched app stops answering with the crash it had.
/// - Report: after an exit nobody asked for, the device's `SystemCrashLogs` is read with a bounded, backing-off wait
///   (2-20 s): a reading under a signal, not a poll. A new `.ips` is parsed by the shared `IOSCrashReportParser`.
/// - History: names newer than the saved cursor (`IOSDeviceCrashCursorStore`), oldest first.
///
/// A channel that drops while the tunnel lives is reopened once; if that fails, or it drops again, it is logged and
/// the process stays tracked without a monitor (the next re-reading tells if it left). The watcher never retires
/// itself for a channel: the Session's own power watch ends the generation.
actor IOSDeviceCrashWatcher {
    /// Where a physical iPhone installs user apps (`/private/var/containers/Bundle/Application/<id>/X.app`, lowercase,
    /// unlike the simulator's `data/Containers`); system apps live elsewhere and are skipped.
    static let userApplicationMarker = "/containers/bundle/application/"

    private struct Tracked: Hashable {
        let applicationID: String
        let processName: String
        let startedAt: Date
        /// First seen in a re-reading that Trail's own action caused: watched before the others.
        let openedByTrail: Bool
    }

    private struct Monitor {
        let token: UInt64
        var channel: (any IOSDeviceChannel)?
        let reopened: Bool
    }

    private struct ChannelEvent: Sendable {
        let pid: UInt32
        let token: UInt64
        let event: IOSDeviceChannelEvent
    }

    private let udid: String
    private let services: any IOSDeviceServices
    private let expectedExits: IOSDeviceExpectedExits
    private var applications: [InstalledApplication]
    private let configuration: IOSDeviceCrashConfiguration
    private let continuation: AsyncThrowingStream<CrashEvidence, any Error>.Continuation
    private let processStarts: AsyncStream<IOSDeviceProcessStart>?
    private let applicationChanges: AsyncStream<Void>?
    private let selectionChanges: AsyncStream<Void>?
    private let refreshCues: AsyncStream<Void>?
    private let inventoryChanges: AsyncStream<Void>?
    private let selectedApplication: @Sendable () async -> String?
    private let now: @Sendable () -> Date
    private let pause: @Sendable (Duration) async throws -> Void
    private let parser = IOSCrashReportParser()
    private let channelEvents: AsyncStream<ChannelEvent>
    private let channelSink: AsyncStream<ChannelEvent>.Continuation

    private var tracked: [UInt32: Tracked] = [:]
    private var monitors: [UInt32: Monitor] = [:]
    /// Pids whose termination was reported but that a re-reading may still list for a moment.
    private var terminated: Set<UInt32> = []
    /// Pids whose channel could not be (re)opened: tracked, never monitored again; the re-reading diff covers them.
    private var unmonitorable: Set<UInt32> = []
    private var nextToken: UInt64 = 0
    private var baselineRead = false
    private var scanning = false
    private var rescanNeeded = false
    private var applicationRefreshNeeded = false
    private var activitySinceLastRead = false
    /// When the last re-reading of the process list finished: the next waits until `minimumRescanInterval` after it.
    private var lastReadAt: Date?
    private var seenReports: Set<String> = []
    private var tasks: [Task<Void, Never>] = []
    private var refreshTask: Task<Void, Never>?
    private var reads: [Task<Void, Never>] = []
    private var stopped = false

    init(
        udid: String,
        services: any IOSDeviceServices,
        expectedExits: IOSDeviceExpectedExits,
        applications: [InstalledApplication],
        configuration: IOSDeviceCrashConfiguration,
        continuation: AsyncThrowingStream<CrashEvidence, any Error>.Continuation,
        processStarts: AsyncStream<IOSDeviceProcessStart>? = nil,
        applicationChanges: AsyncStream<Void>? = nil,
        selectionChanges: AsyncStream<Void>? = nil,
        refreshCues: AsyncStream<Void>? = nil,
        inventoryChanges: AsyncStream<Void>? = nil,
        selectedApplication: @escaping @Sendable () async -> String? = { nil },
        now: @escaping @Sendable () -> Date = { Date() },
        pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.udid = udid
        self.services = services
        self.expectedExits = expectedExits
        self.applications = applications
        self.configuration = configuration
        self.continuation = continuation
        self.processStarts = processStarts
        self.applicationChanges = applicationChanges
        self.selectionChanges = selectionChanges
        self.refreshCues = refreshCues
        self.inventoryChanges = inventoryChanges
        self.selectedApplication = selectedApplication
        self.now = now
        self.pause = pause
        let (events, sink) = AsyncStream<ChannelEvent>.makeStream()
        channelEvents = events
        channelSink = sink
    }

    /// Reads the starting state (processes and report names already there are history, never live), opens the
    /// monitors and starts listening for events.
    func start() async throws {
        let channelEvents = channelEvents
        if let processStarts {
            tasks.append(Task { [weak self] in
                for await start in processStarts { await self?.processStarted(start) }
            })
        }
        if let applicationChanges {
            tasks.append(Task { [weak self] in
                for await _ in applicationChanges { await self?.refresh() }
            })
        }
        if let selectionChanges {
            tasks.append(Task { [weak self] in
                for await _ in selectionChanges { await self?.selectionChanged() }
            })
        }
        if let refreshCues {
            tasks.append(Task { [weak self] in
                for await _ in refreshCues { await self?.refresh() }
            })
        }
        if let inventoryChanges {
            tasks.append(Task { [weak self] in
                for await _ in inventoryChanges { await self?.inventoryChanged() }
            })
        }
        tasks.append(Task { [weak self] in
            for await event in channelEvents { await self?.handle(event) }
        })
        try await scan()
        seenReports = Set(try await reportNames())
    }

    /// A cue that a process may be new (the device was locked or unlocked): one coalesced re-reading of the process
    /// list.
    func refresh() {
        requestRefresh()
    }

    /// A cue that installed apps changed (install, update, uninstall): reload the known app list before re-reading
    /// processes so newly installed or re-signed bundles match.
    private func inventoryChanged() {
        applicationRefreshNeeded = true
        requestRefresh()
    }

    func stop() {
        guard !stopped else { return }
        shutDown()
        continuation.finish()
    }

    /// Cancels the listeners and closes every channel (the Runtime's `.ending`).
    private func shutDown() {
        stopped = true
        for task in tasks { task.cancel() }
        tasks.removeAll()
        refreshTask?.cancel()
        refreshTask = nil
        for read in reads { read.cancel() }
        reads.removeAll()
        channelSink.finish()
        let channels = monitors.values.compactMap(\.channel)
        monitors.removeAll()
        close(channels)
    }

    private func close(_ channels: [any IOSDeviceChannel]) {
        guard !channels.isEmpty else { return }
        let udid = udid
        Task {
            for channel in channels {
                do {
                    try await channel.close()
                } catch {
                    IOSDeviceToolsLog.crashes.debug(
                        "termination channel close failed",
                        ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
                    )
                }
            }
        }
    }

    // MARK: Events

    /// Trail launched, activated or opened a URL. A launch with its pid is tracked and watched right away, with no
    /// reading of the process list; without one (a URL, a device that gave no pid) the list is read again.
    private func processStarted(_ start: IOSDeviceProcessStart) async {
        guard !stopped else { return }
        guard let pid = start.pid, pid != 0, let applicationID = start.applicationID,
              let application = applications.first(where: { $0.applicationID == applicationID && Self.isUserApplication($0) })
        else {
            activitySinceLastRead = true
            requestRefresh()
            return
        }
        guard tracked[pid] == nil else { return }
        let at = now()
        terminated.remove(pid)
        unmonitorable.remove(pid)
        let process = Tracked(
            applicationID: application.applicationID,
            processName: start.executable.flatMap(Self.processName) ?? application.name,
            startedAt: at,
            openedByTrail: true
        )
        tracked[pid] = process
        if baselineRead {
            continuation.yield(.processStarted(CrashProcessStart(
                pid: Int32(truncatingIfNeeded: pid),
                applicationID: process.applicationID,
                processName: process.processName,
                at: at
            )))
        }
        await fillMonitors(underTest: await selectedApplication())
        IOSDeviceToolsLog.crashes.debug(
            "crash watch took a launched pid",
            ["device": .id(udid), "pid": .public(Int(pid)), "monitored": .public(monitors.count)]
        )
    }

    /// The app under test changed: a process of it that is already tracked gets a monitor now, with no reading.
    private func selectionChanged() async {
        guard !stopped, baselineRead else { return }
        await fillMonitors(underTest: await selectedApplication())
    }

    /// Coalesces the cues of the next `discoveryDebounce` into one reading, held until `minimumRescanInterval` after
    /// the last one. Never re-arms by itself.
    private func requestRefresh() {
        guard !stopped, refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.pause(self.configuration.discoveryDebounce)
                if let quiet = await self.remainingQuiet() {
                    try await self.pause(quiet)
                }
            } catch {
                return
            }
            await self.runRefresh()
        }
    }

    /// How long until a re-reading is allowed again; nil when it is now.
    private func remainingQuiet() -> Duration? {
        guard let lastReadAt else { return nil }
        let minimum = configuration.minimumRescanInterval
        let minimumSeconds = Double(minimum.components.seconds) + Double(minimum.components.attoseconds) / 1e18
        let elapsed = now().timeIntervalSince(lastReadAt)
        guard elapsed >= 0, elapsed < minimumSeconds else { return nil }
        return .milliseconds(Int(((minimumSeconds - elapsed) * 1000).rounded(.up)))
    }

    private func runRefresh() async {
        refreshTask = nil
        guard !stopped else { return }
        do {
            try await scan()
        } catch is CancellationError {
            return
        } catch {
            IOSDeviceToolsLog.crashes.debug(
                "process re-reading failed",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
        }
    }

    private func handle(_ received: ChannelEvent) async {
        guard !stopped, let monitor = monitors[received.pid], monitor.token == received.token else { return }
        switch received.event {
        case let .element(data):
            let termination: IOSDeviceProcessTermination
            do {
                termination = try JSONDecoder().decode(IOSDeviceProcessTermination.self, from: data)
            } catch {
                IOSDeviceToolsLog.crashes.debug(
                    "termination status unreadable",
                    ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
                )
                // The pid still ended: only the signal is unknown.
                terminationReported(IOSDeviceProcessTermination(pid: received.pid))
                return
            }
            terminationReported(termination)
        case let .ended(failure):
            await channelDropped(pid: received.pid, failure: failure)
        case let .issue(text):
            IOSDeviceToolsLog.crashes.debug(
                "termination channel event unreadable",
                ["device": .id(udid), "detail": .private(text)]
            )
        }
    }

    /// The channel ended with no status: reopen it once, else only log. Never ends the watch.
    private func channelDropped(pid: UInt32, failure: IOSDeviceServiceFailure?) async {
        guard let monitor = monitors[pid] else { return }
        IOSDeviceToolsLog.crashes.debug(
            "termination channel dropped",
            [
                "device": .id(udid), "reopened": .private(String(monitor.reopened)),
                "error": .private(failure.map { String(describing: $0) } ?? "ended without status"),
            ]
        )
        monitors[pid] = nil
        guard !monitor.reopened, tracked[pid] != nil else {
            unmonitorable.insert(pid)
            return
        }
        await openMonitor(pid: pid, reopened: true)
    }

    // MARK: Termination

    /// The device said `pid` is gone: classifies it (P-c) and reports it unless Trail asked for it.
    private func terminationReported(_ termination: IOSDeviceProcessTermination) {
        let pid = termination.pid
        let channel = monitors.removeValue(forKey: pid)?.channel
        close(channel.map { [$0] } ?? [])
        guard let process = tracked.removeValue(forKey: pid) else { return }
        terminated.insert(pid)
        exited(pid: pid, process: process, at: now(), how: termination)
        // A process ended: another may have taken its place, and a monitor slot is free.
        requestRefresh()
    }

    /// `true` for a fatal signal or a core dump (P-c); `SIGKILL`/`SIGTERM` and a plain exit are not by themselves.
    static func isCrashLike(_ termination: IOSDeviceProcessTermination) -> Bool {
        CrashProcessExit.isFatal(
            terminatingSignal: termination.terminatingSignal,
            coreDumpCreated: termination.wasCoreDumpCreated
        )
    }

    private static func description(of termination: IOSDeviceProcessTermination) -> String? {
        var parts: [String] = []
        if let signal = termination.terminatingSignal { parts.append("signal=\(signal)") }
        if termination.wasCoreDumpCreated == true { parts.append("coreDump=true") }
        if let code = termination.exitCode { parts.append("exitCode=\(code)") }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private func exited(pid: UInt32, process: Tracked, at: Date, how: IOSDeviceProcessTermination?) {
        guard !expectedExits.covers(applicationID: process.applicationID, at: at) else { return }
        continuation.yield(.processExited(CrashProcessExit(
            pid: Int32(truncatingIfNeeded: pid),
            applicationID: process.applicationID,
            processName: process.processName,
            at: at,
            source: CrashSource(
                kind: .processExit,
                reference: String(pid),
                excerpt: how.flatMap(Self.description(of:)),
                capturedAt: at
            ),
            terminatingSignal: how?.terminatingSignal,
            coreDumpCreated: how?.wasCoreDumpCreated
        )))
        let read = Task { [weak self] in
            guard let self else { return }
            await self.readReports(after: process, pid: pid)
        }
        reads.append(read)
    }

    // MARK: Processes

    /// One reading of the process list: starts of app processes since the last one, exits of the ones with no
    /// monitor, and monitors for the new ones. Readings never overlap; one requested meanwhile runs right after.
    func scan() async throws {
        if scanning {
            rescanNeeded = true
            return
        }
        scanning = true
        defer { scanning = false }
        repeat {
            rescanNeeded = false
            if applicationRefreshNeeded {
                applicationRefreshNeeded = false
                await reloadApplications()
            }
            try await readProcesses()
        } while (rescanNeeded || applicationRefreshNeeded) && !stopped
    }

    private func reloadApplications() async {
        do {
            let apps = try await services.installedApps(includeHidden: false)
            guard !stopped else { return }
            applications = try Self.mapInstalledApplications(apps)
        } catch is CancellationError {
            return
        } catch {
            IOSDeviceToolsLog.crashes.debug(
                "crash watch applications refresh failed",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
        }
    }

    static func mapInstalledApplications(_ apps: [IOSDeviceInstalledApp]) throws -> [InstalledApplication] {
        try apps.map {
            try InstalledApplication(
                applicationID: $0.bundleIdentifier,
                name: $0.name,
                isSystem: $0.isFirstParty,
                bundlePath: $0.path,
                version: $0.version,
                build: $0.bundleVersion
            )
        }
    }

    private func readProcesses() async throws {
        let processes = try await services.runningProcesses()
        guard !stopped else { return }
        let at = now()
        lastReadAt = at
        let underTest = await selectedApplication()
        let byTrail = activitySinceLastRead
        activitySinceLastRead = false
        var current: [UInt32: Tracked] = [:]
        var listed: Set<UInt32> = []
        for process in processes {
            listed.insert(process.pid)
            guard !terminated.contains(process.pid), let application = application(of: process) else { continue }
            current[process.pid] = tracked[process.pid] ?? Tracked(
                applicationID: application.applicationID,
                processName: Self.processName(process.executable) ?? application.name,
                startedAt: at,
                openedByTrail: byTrail
            )
        }
        // A monitored process stays tracked until its channel reports it, even if the list no longer shows it.
        for (pid, process) in tracked where current[pid] == nil && monitors[pid] != nil {
            current[pid] = process
        }
        terminated.formIntersection(listed)
        unmonitorable.formIntersection(listed)
        let before = tracked
        tracked = current
        if baselineRead {
            for (pid, process) in current where before[pid] == nil {
                continuation.yield(.processStarted(CrashProcessStart(
                    pid: Int32(truncatingIfNeeded: pid),
                    applicationID: process.applicationID,
                    processName: process.processName,
                    at: at
                )))
            }
            // A monitored process that left the list reports through its channel; only the others are told here.
            for (pid, process) in before where current[pid] == nil && monitors[pid] == nil {
                exited(pid: pid, process: process, at: at, how: nil)
            }
        }
        baselineRead = true
        await fillMonitors(underTest: underTest)
        IOSDeviceToolsLog.crashes.debug(
            "crash watch processes read",
            [
                "device": .id(udid),
                "processes": .public(processes.count),
                "tracked": .public(tracked.count),
                "monitored": .public(monitors.count),
                "openedByTrail": .public(byTrail),
            ]
        )
    }

    /// Opens monitors for the tracked processes worth one (the app under test, or one Trail opened) that have none, in
    /// priority order (app under test, opened by Trail, newest pid), up to the cap. Other app processes get none: each
    /// channel is a service connection on the phone. At the cap, a process of a
    /// higher rank takes the slot of the lowest-ranked monitored one: an app relaunched by Trail gets a new pid and
    /// must be watched (a crash seen only as `history` after the reopen).
    private func fillMonitors(underTest: String?) async {
        func rank(_ pid: UInt32) -> (Int, Int, UInt32) {
            guard let process = tracked[pid] else { return (0, 0, pid) }
            return (process.applicationID == underTest ? 1 : 0, process.openedByTrail ? 1 : 0, pid)
        }
        let candidates = tracked.keys
            .filter { monitors[$0] == nil && !unmonitorable.contains($0) }
            .filter { rank($0).0 + rank($0).1 > 0 }
            .sorted { rank($0) > rank($1) }
        for pid in candidates {
            guard !stopped else { return }
            if monitors.count >= configuration.maximumMonitoredProcesses {
                let candidate = rank(pid)
                guard candidate.0 + candidate.1 > 0,
                      let lowest = monitors.keys.min(by: { rank($0) < rank($1) }),
                      rank(lowest) < candidate
                else { return }
                evictMonitor(pid: lowest)
            }
            await openMonitor(pid: pid, reopened: false)
        }
    }

    /// Frees a monitor's slot: the process stays tracked, and the next re-reading tells if it left.
    private func evictMonitor(pid: UInt32) {
        guard let monitor = monitors.removeValue(forKey: pid) else { return }
        if let channel = monitor.channel { close([channel]) }
        IOSDeviceToolsLog.crashes.debug(
            "termination channel yielded to a higher-priority process",
            ["device": .id(udid), "pid": .public(Int(pid))]
        )
    }

    private func openMonitor(pid: UInt32, reopened: Bool) async {
        nextToken += 1
        let token = nextToken
        monitors[pid] = Monitor(token: token, channel: nil, reopened: reopened)
        let sink = channelSink
        do {
            let channel = try await services.openTerminationMonitor(pid: pid) { event in
                sink.yield(ChannelEvent(pid: pid, token: token, event: event))
            }
            guard !stopped, monitors[pid]?.token == token else {
                close([channel])
                return
            }
            monitors[pid]?.channel = channel
            IOSDeviceToolsLog.crashes.debug(
                "termination channel opened",
                ["device": .id(udid), "pid": .public(Int(pid)), "reopened": .public(reopened)]
            )
        } catch {
            if monitors[pid]?.token == token { monitors[pid] = nil }
            unmonitorable.insert(pid)
            IOSDeviceToolsLog.crashes.debug(
                "termination channel not opened",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
        }
    }

    private func application(of process: IOSDeviceProcess) -> InstalledApplication? {
        guard let executable = process.executable.map(Self.normalized) else { return nil }
        return applications.first { app in
            // Apple's removable apps (Maps, Stocks…) also live under the user marker; they are not the user's apps.
            guard Self.isUserApplication(app), let path = app.bundlePath.map(Self.normalized) else { return false }
            return executable == path || executable.hasPrefix(path + "/")
        }
    }

    /// An app the user installed: Apple's removable apps (Maps, Stocks…) also live under the user marker and are not.
    private static func isUserApplication(_ app: InstalledApplication) -> Bool {
        guard !app.isSystem, let path = app.bundlePath.map(normalized), !path.isEmpty else { return false }
        return path.lowercased().contains(userApplicationMarker)
    }

    private static func normalized(_ path: String) -> String {
        var path = path
        if path.hasPrefix("file://") {
            // A process URL is percent-encoded (`Trail%20Sample.app`); the installation proxy's bundle path is not.
            path.removeFirst("file://".count)
            path = path.removingPercentEncoding ?? path
        }
        if path.hasPrefix("/private/") { path.removeFirst("/private".count) }
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private static func processName(_ executable: String?) -> String? {
        executable.map(normalized)?.split(separator: "/").last.map(String.init)
    }

    // MARK: Reports

    /// After an exit: looks for the report at 2, 6, 14, 30 s (cumulative of the configured delays) until one of this
    /// process shows up.
    private func readReports(after process: Tracked, pid: UInt32) async {
        for delay in configuration.reportReadDelays {
            do {
                try await pause(delay)
            } catch {
                return
            }
            guard !stopped else { return }
            do {
                let found = try await emitNewReports(discovery: .live)
                if found.contains(where: { $0.pid == Int32(truncatingIfNeeded: pid) || $0.applicationID == process.applicationID }) {
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                IOSDeviceToolsLog.crashes.debug(
                    "crash report read failed",
                    ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
                )
            }
        }
    }

    /// Reads every report name not seen yet and yields the crashes among them.
    @discardableResult
    func emitNewReports(discovery: CrashDiscovery) async throws -> [CrashSystemReport] {
        let names = try await reportNames()
        let fresh = names.filter { !seenReports.contains($0) }
        guard !fresh.isEmpty else { return [] }
        var reports: [CrashSystemReport] = []
        for name in fresh.sorted(by: Self.orderedByStamp) {
            seenReports.insert(name)
            if let report = await readReport(named: name) {
                reports.append(report)
                continuation.yield(.systemReport(report, discovery: discovery))
            }
        }
        saveCursor(names)
        return reports
    }

    private func reportNames() async throws -> [String] {
        try await services.listFiles(domain: .systemCrashLogs, path: "")
            .filter { $0.hasSuffix(".\(IOSCrashReportParser.fileExtension)") }
    }

    /// Pulls and parses one report; nil (logged) when it is not a crash of a process or cannot be read.
    private func readReport(named name: String) async -> CrashSystemReport? {
        // The identifier names a directory on the Mac: only a path-safe one may.
        guard IOSDeviceUDID.isPathSafe(udid) else {
            IOSDeviceToolsLog.crashes.debug(
                "device report not pulled: identifier is not a safe path component",
                ["device": .id(udid)]
            )
            return nil
        }
        let directory = configuration.reportsDirectory.appendingPathComponent(udid, isDirectory: true)
        let destination = directory.appendingPathComponent((name as NSString).lastPathComponent, isDirectory: false)
        do {
            // Crash reports are device data: 0700 folders, 0600 files, like the rest of the daemon state.
            let manager = FileManager.default
            for folder in [configuration.reportsDirectory, directory] {
                try manager.createDirectory(
                    at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            }
            _ = try await services.pullFile(domain: .systemCrashLogs, path: name, to: destination)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            let data = try Data(contentsOf: destination)
            return try parser.parse(data, path: destination, capturedAt: now()).report
        } catch let failure as IOSCrashReportParser.Failure {
            // Not a crash of a process (jetsam, stackshot) or not a report: nothing to keep.
            IOSDeviceToolsLog.crashes.debug(
                "device report skipped",
                ["device": .id(udid), "failure": .private(String(describing: failure))]
            )
            try? FileManager.default.removeItem(at: destination)
            return nil
        } catch {
            IOSDeviceToolsLog.crashes.debug(
                "device report unreadable",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
            return nil
        }
    }

    // MARK: History and cursor

    /// Reports newer than the cursor, oldest first; marks them seen so the live reading does not repeat them.
    func history() async throws -> [CrashSystemReport] {
        let names = try await reportNames()
        let cursor = configuration.cursors.cursor(udid: udid)
        var candidates = names.sorted(by: Self.orderedByStamp).filter { name in
            guard let cursor, let stamp = Self.stamp(of: name) else { return true }
            return stamp > cursor
        }
        if cursor == nil, candidates.count > configuration.firstHistoryLimit {
            candidates = Array(candidates.suffix(configuration.firstHistoryLimit))
        }
        var reports: [CrashSystemReport] = []
        for name in candidates {
            if let report = await readReport(named: name) { reports.append(report) }
        }
        saveCursor(names)
        return reports.sorted { $0.occurredAt < $1.occurredAt }
    }

    private func saveCursor(_ names: [String]) {
        guard let newest = names.compactMap(Self.stamp(of:)).max() else { return }
        if let saved = configuration.cursors.cursor(udid: udid), saved >= newest { return }
        configuration.cursors.save(newest, udid: udid)
    }

    static func stamp(of name: String) -> String? {
        (name as NSString).lastPathComponent
            .firstMatch(of: /(\d{4}-\d{2}-\d{2}-\d{6})(?:[-.][^\/]*)?\.ips$/)
            .map { String($0.1) }
    }

    /// Oldest first; a name without a stamp sorts before the stamped ones.
    static func orderedByStamp(_ lhs: String, _ rhs: String) -> Bool {
        (stamp(of: lhs) ?? "", lhs) < (stamp(of: rhs) ?? "", rhs)
    }

    /// A one-off history read for `CrashEvidenceProvider.history`, with no live reading.
    static func readHistory(
        udid: String,
        services: any IOSDeviceServices,
        applications: [InstalledApplication],
        configuration: IOSDeviceCrashConfiguration
    ) async throws -> [CrashSystemReport] {
        let (_, continuation) = AsyncThrowingStream<CrashEvidence, any Error>.makeStream()
        let watcher = IOSDeviceCrashWatcher(
            udid: udid,
            services: services,
            expectedExits: IOSDeviceExpectedExits(),
            applications: applications,
            configuration: configuration,
            continuation: continuation
        )
        let reports = try await watcher.history()
        continuation.finish()
        return reports
    }
}
