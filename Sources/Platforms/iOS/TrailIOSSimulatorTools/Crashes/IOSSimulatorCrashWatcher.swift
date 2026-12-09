import Darwin
import Foundation
import TrailIOSShared
import TrailIOSSimulator
import TrailRuntime
import TrailTools

/// Watches one booted Simulator for crashes. Reads only; controls nothing.
///
/// - Death: `DispatchSource` process sources (kqueue `EVFILT_PROC NOTE_EXIT`) on the host pid of
///   each user-app process. Measured: the pid `simctl launch` prints is the host pid.
/// - New processes: a fork source on `launchd_sim` triggers an in-process re-read
///   of the guest process table (no `simctl spawn`).
/// - Message: one `log stream` narrowed by predicate to the crash lines processes write about
///   themselves.
/// - Report: a write source on the DiagnosticReports folders; a new `.ips` of this device is read
///   when it lands (2–16 s after the death).
///
/// All mutable state lives on `queue`.
final class IOSSimulatorCrashWatcher: @unchecked Sendable {
    static let userApplicationMarker = "/data/Containers/Bundle/Application/"
    static let rescanCoalesceSeconds: Double = 0.25
    /// How long an app exit waits to tell a crash from the whole Simulator stopping (the budget
    /// is 500 ms).
    static let shutdownSettleSeconds: Double = 0.3
    /// How long an exited user app's pid is still accepted for its crash log lines.
    static let exitedApplicationMemorySeconds: Double = 10
    static let reportRetryDelaySeconds: Double = 1
    static let reportMaximumAttempts = 8
    static let logPredicate = [
        #"eventMessage CONTAINS "Fatal error: ""#,
        #"eventMessage CONTAINS "Precondition failed: ""#,
        #"eventMessage CONTAINS "Assertion failed: ""#,
        #"eventMessage BEGINSWITH "*** Terminating app due to uncaught exception""#,
        #"eventMessage CONTAINS "RCTFatal""#,
        #"eventMessage CONTAINS "Unhandled JS Exception""#,
    ].joined(separator: " OR ")

    private let udid: String
    private let applications: [InstalledApplication]
    private let scanner: IOSDiagnosticReportsScanner
    private let sampler = LaunchdSimProcessSampler()
    private let continuation: AsyncThrowingStream<CrashEvidence, any Error>.Continuation
    private let openLogStream: @Sendable () async throws -> IOSSimulatorLogLineSource
    private let parseLogLine: @Sendable (String) -> LogEntry?
    private let queue: DispatchQueue

    private var rootSource: (any DispatchSourceProcess)?
    private var rootProcessID: Int32?
    private var processSources: [Int32: any DispatchSourceProcess] = [:]
    /// User-app pids that just exited, with when: the crash's log line can arrive after the exit.
    private var recentlyExitedApplications: [Int32: Date] = [:]
    private var folderSources: [any DispatchSourceFileSystemObject] = []
    private var seenReports: Set<String> = []
    private var reportAttempts: [String: Int] = [:]
    private var rescanScheduled = false
    private var logTask: Task<Void, Never>?
    private var stopped = false

    init(
        udid: String,
        applications: [InstalledApplication],
        scanner: IOSDiagnosticReportsScanner,
        continuation: AsyncThrowingStream<CrashEvidence, any Error>.Continuation,
        openLogStream: @escaping @Sendable () async throws -> IOSSimulatorLogLineSource,
        parseLogLine: @escaping @Sendable (String) -> LogEntry?
    ) {
        self.udid = udid
        self.applications = applications
        self.scanner = scanner
        self.continuation = continuation
        self.openLogStream = openLogStream
        self.parseLogLine = parseLogLine
        queue = DispatchQueue(label: "app.vivaz.trail.ios-crashes.\(udid)")
    }

    func start() throws {
        guard let root = sampler.rootProcessID(udid: udid) else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The iOS Simulator is not booted; there is nothing to watch for crashes.",
                details: [.init(key: "udid", value: udid)]
            )
        }
        queue.sync {
            // Reports already on disk are history (read by `history`), never a live crash.
            seenReports = Set(scanner.reportFiles().keys)
            rootProcessID = root
            watchRoot(root)
            watchReportFolders()
            rescan()
        }
        startLogStream()
    }

    func stop() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            rootSource?.cancel()
            rootSource = nil
            for source in processSources.values { source.cancel() }
            processSources.removeAll()
            for source in folderSources { source.cancel() }
            folderSources.removeAll()
        }
        queue.sync { logTask }?.cancel()
        continuation.finish()
    }

    // MARK: Processes

    private func watchRoot(_ root: Int32) {
        let source = DispatchSource.makeProcessSource(identifier: root, eventMask: [.fork, .exit], queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, let events = rootSource?.data else { return }
            if events.contains(.exit) {
                IOSCrashCaptureLog.logger.debug("launchd_sim exited; the Simulator stopped", ["device": .id(udid)])
                // Off the queue: stopping synchronizes on it.
                DispatchQueue.global().async { [weak self] in self?.stop() }
                return
            }
            scheduleRescan()
        }
        source.resume()
        rootSource = source
    }

    private func scheduleRescan() {
        guard !rescanScheduled, !stopped else { return }
        rescanScheduled = true
        queue.asyncAfter(deadline: .now() + Self.rescanCoalesceSeconds) { [weak self] in
            guard let self else { return }
            rescanScheduled = false
            rescan()
        }
    }

    private func rescan() {
        guard !stopped, let processes = sampler.guestProcesses(udid: udid) else { return }
        for process in processes where processSources[process.pid] == nil {
            guard process.executablePath.contains(Self.userApplicationMarker) else { continue }
            arm(process)
        }
    }

    private func arm(_ process: LaunchdSimGuestProcess) {
        let pid = process.pid
        // The bundle's own Info.plist names the app; the installed-apps list is a snapshot from
        // when the watch opened and misses anything installed since (each install is a new path).
        let applicationID = Self.bundleIdentifier(executablePath: process.executablePath)
            ?? applications.first { application in
                guard let bundlePath = application.bundlePath else { return false }
                return process.executablePath.hasPrefix(bundlePath.hasSuffix("/") ? bundlePath : bundlePath + "/")
            }?.applicationID
        let processName = process.executablePath.split(separator: "/").last.map(String.init) ?? "?"

        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        source.setEventHandler { [weak self] in
            self?.processExited(pid: pid, applicationID: applicationID, processName: processName)
        }
        source.resume()
        processSources[pid] = source
        continuation.yield(.processStarted(CrashProcessStart(
            pid: pid,
            applicationID: applicationID,
            processName: processName,
            at: Date()
        )))
        // A process that ended between the table read and the source never fires: check once.
        if kill(pid, 0) == -1, errno == ESRCH {
            processExited(pid: pid, applicationID: applicationID, processName: processName)
        }
    }

    /// `CFBundleIdentifier` of the `.app` that holds `executablePath` (`…/X.app/X`), read from the
    /// host's copy of the Simulator's file system; nil when there is no readable Info.plist.
    static func bundleIdentifier(executablePath: String) -> String? {
        guard let appRange = executablePath.range(of: ".app/", options: .backwards) else { return nil }
        let bundle = String(executablePath[..<appRange.lowerBound]) + ".app"
        let plist = URL(fileURLWithPath: bundle).appendingPathComponent("Info.plist")
        do {
            let data = try Data(contentsOf: plist)
            let object = try PropertyListSerialization.propertyList(from: data, format: nil)
            guard let identifier = (object as? [String: Any])?["CFBundleIdentifier"] as? String,
                  !identifier.isEmpty
            else { return nil }
            return identifier
        } catch {
            IOSCrashCaptureLog.logger.debug(
                "App bundle identifier unreadable",
                ["path": .private(plist.path), "error.type": .type(of: error)]
            )
            return nil
        }
    }

    private func processExited(pid: Int32, applicationID: String?, processName: String) {
        guard let source = processSources.removeValue(forKey: pid) else { return }
        source.cancel()
        let now = Date()
        recentlyExitedApplications[pid] = now
        let exit = CrashProcessExit(
            pid: pid,
            applicationID: applicationID,
            processName: processName,
            at: now,
            source: CrashSource(kind: .processExit, reference: "pid \(pid)", capturedAt: now)
        )
        // At once, so an action in flight waits for the crash evidence instead of answering first.
        continuation.yield(.processEnded(exit))
        // A Simulator shutting down (Trail, Xcode or `simctl`) ends every app just before
        // `launchd_sim`: wait a moment and drop the exit if the device itself went away.
        queue.asyncAfter(deadline: .now() + Self.shutdownSettleSeconds) { [weak self] in
            guard let self, !stopped else { return }
            if let root = rootProcessID, kill(root, 0) == -1, errno == ESRCH {
                IOSCrashCaptureLog.logger.debug(
                    "App exit during Simulator shutdown dropped",
                    ["device": .id(udid), "pid": .public(pid)]
                )
                return
            }
            continuation.yield(.processExited(exit))
        }
    }

    // MARK: Reports

    private func watchReportFolders() {
        for directory in scanner.directories {
            let descriptor = open(directory.path, O_EVTONLY)
            guard descriptor >= 0 else {
                IOSCrashCaptureLog.logger.debug(
                    "Crash report folder not watchable",
                    ["folder": .private(directory.path), "errno": .public(errno)]
                )
                continue
            }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: queue)
            source.setEventHandler { [weak self] in self?.readNewReports() }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            folderSources.append(source)
        }
    }

    private func readNewReports() {
        guard !stopped else { return }
        for (name, file) in scanner.reportFiles() where !seenReports.contains(name) {
            readReport(name: name, file: file)
        }
    }

    private func readReport(name: String, file: URL) {
        guard !stopped, !seenReports.contains(name) else { return }
        if let report = scanner.read(file, udid: udid, capturedAt: Date()) {
            seenReports.insert(name)
            reportAttempts[name] = nil
            continuation.yield(.systemReport(report, discovery: .live))
            return
        }
        // Another device's report, or one still being written: read again a few times.
        let attempts = (reportAttempts[name] ?? 0) + 1
        guard attempts < Self.reportMaximumAttempts else {
            seenReports.insert(name)
            reportAttempts[name] = nil
            return
        }
        reportAttempts[name] = attempts
        queue.asyncAfter(deadline: .now() + Self.reportRetryDelaySeconds) { [weak self] in
            self?.readReport(name: name, file: file)
        }
    }

    // MARK: Log

    /// Whether the log line's process is one of the user's apps. The Simulator's log carries every
    /// process, and a system one dying in a Swift trap (`PosterBoard`, measured on the iPhone
    /// Duo) would otherwise become a crash with no app, which concerns any action. An app not armed
    /// yet (it just launched) is looked up in the process table.
    private func isUserApplication(pid: Int32) -> Bool {
        if queue.sync(execute: { isArmedOrRecentlyExited(pid: pid) }) { return true }
        guard let process = sampler.guestProcesses(udid: udid)?.first(where: { $0.pid == pid }) else { return false }
        return process.executablePath.contains(Self.userApplicationMarker)
    }

    /// A pid armed now, or a user app that exited within `exitedApplicationMemorySeconds`: its crash
    /// line may reach the log after the process is gone. Called on `queue`.
    private func isArmedOrRecentlyExited(pid: Int32) -> Bool {
        if processSources[pid] != nil { return true }
        let now = Date()
        recentlyExitedApplications = recentlyExitedApplications.filter {
            now.timeIntervalSince($0.value) < Self.exitedApplicationMemorySeconds
        }
        return recentlyExitedApplications[pid] != nil
    }

    private func startLogStream() {
        let openLogStream = openLogStream
        let parseLogLine = parseLogLine
        let continuation = continuation
        let udid = udid
        let task = Task { [weak self] in
            let reader = CrashLogSignalReader()
            var delay: UInt64 = 1_000_000_000
            while !Task.isCancelled {
                do {
                    let source = try await openLogStream()
                    delay = 1_000_000_000
                    do {
                        for try await event in source.events {
                            guard case let .line(raw) = event, let entry = parseLogLine(raw),
                                  let signal = reader.signal(in: entry, at: Date())
                            else { continue }
                            if let pid = signal.pid, self?.isUserApplication(pid: pid) == false {
                                IOSCrashCaptureLog.logger.debug(
                                    "Crash log line of a system process ignored",
                                    ["device": .id(udid), "pid": .public(Int(pid))]
                                )
                                continue
                            }
                            continuation.yield(.logSignal(signal))
                        }
                    } catch {
                        await source.close()
                        throw error
                    }
                    await source.close()
                } catch is CancellationError {
                    return
                } catch {
                    IOSCrashCaptureLog.logger.debug(
                        "Crash log stream ended; reopening",
                        ["device": .id(udid), "error": .error(error)]
                    )
                }
                do {
                    try await Task.sleep(nanoseconds: delay)
                } catch {
                    return
                }
                delay = min(delay * 2, 30_000_000_000)
            }
        }
        queue.sync {
            if stopped { task.cancel() } else { logTask = task }
        }
    }
}

extension IOSSimulatorToolsProvider: CrashEvidenceProvider {
    public func watch(_ target: CrashWatchTarget) async throws -> CrashEvidenceSubscription {
        try requireIOSSimulatorDevice(target.deviceID)
        let udid = target.deviceID.nativeIdentifier
        let (events, continuation) = AsyncThrowingStream<CrashEvidence, any Error>
            .makeStream(bufferingPolicy: .bufferingOldest(256))
        let command = SimulatorCommand(
            executable: configuration.xcrunPath,
            arguments: [
                "simctl", "spawn", udid,
                "log", "stream", "--style", "ndjson",
                "--predicate", IOSSimulatorCrashWatcher.logPredicate,
            ]
        )
        let logFollower = logFollower
        let maximumLineBytes = effectiveMaximumLogLineBytes
        let watcher = IOSSimulatorCrashWatcher(
            udid: udid,
            applications: target.applications,
            scanner: IOSDiagnosticReportsScanner(),
            continuation: continuation,
            openLogStream: {
                try await logFollower.open(
                    command,
                    maximumLineBytes: maximumLineBytes,
                    bufferCapacity: LogFollowLimits.maximumBufferedEvents
                )
            },
            parseLogLine: { raw in
                guard case let .entry(entry) = IOSLogBackfillParser().parseFollowLine(
                    raw,
                    maximumRawLineBytes: maximumLineBytes
                ) else { return nil }
                return entry
            }
        )
        try watcher.start()
        continuation.onTermination = { @Sendable _ in watcher.stop() }
        return CrashEvidenceSubscription(events: events, close: { watcher.stop() })
    }

    public func history(_ target: CrashWatchTarget) async throws -> [CrashSystemReport] {
        try requireIOSSimulatorDevice(target.deviceID)
        return IOSDiagnosticReportsScanner().reports(udid: target.deviceID.nativeIdentifier)
    }

    private func requireIOSSimulatorDevice(_ deviceID: DeviceID) throws {
        guard deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator crash watcher cannot serve this device namespace.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
    }
}
