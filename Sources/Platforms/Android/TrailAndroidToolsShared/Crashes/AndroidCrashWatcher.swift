import Foundation
import TrailAndroidShared
import TrailRuntime
import TrailTools

/// Watches one running Android device (emulator or physical) for crashes. Reads only; controls nothing.
///
/// One `adb logcat` stream over the `crash`, `main` and `system` buffers, filtered on the device
/// to the four tags `AndroidCrashLogReader` reads. After a death, dropbox is read a few times
/// until the system's report lands (seconds later, measured), and each new entry is a report.
actor AndroidCrashWatcher {
    /// When dropbox is read after a death, in seconds; the report usually lands within seconds.
    static let dropboxReadDelays: [Double] = [2, 5, 10, 20]
    /// When dropbox is read after an `ANR in` line: the system adds the entry before it prints the
    /// line (measured, Android 16: 5 ms), so the first read comes at once and the touch that raised
    /// the ANR can still answer with it.
    static let anrDropboxReadDelays: [Double] = [0.5, 2, 5, 10]
    /// A block in progress is closed after this much quiet.
    static let flushAfterQuietSeconds: Double = 0.3

    private let serial: String
    private let adbPath: String
    private let timeZone: TimeZone
    private let commandExecutor: any AndroidCommandExecuting
    private let follower: any AndroidLogFollowing
    private let continuation: AsyncThrowingStream<CrashEvidence, any Error>.Continuation

    private var reader = AndroidCrashLogReader()
    private var seenReports: Set<String>
    private var streamTask: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?
    private var dropboxTask: Task<Void, Never>?
    /// When dropbox is read next, one entry per pending read of every death or ANR seen. A new
    /// death adds its reads and never pushes back one already due: Android logs a death for every
    /// process it reclaims, and a busy device would otherwise never read.
    private var dropboxDeadlines: [Date] = []
    private var stopped = false

    init(
        serial: String,
        adbPath: String,
        timeZone: TimeZone,
        knownReports: Set<String>,
        commandExecutor: any AndroidCommandExecuting,
        follower: any AndroidLogFollowing,
        continuation: AsyncThrowingStream<CrashEvidence, any Error>.Continuation
    ) {
        self.serial = serial
        self.adbPath = adbPath
        self.timeZone = timeZone
        seenReports = knownReports
        self.commandExecutor = commandExecutor
        self.follower = follower
        self.continuation = continuation
    }

    func start(logcatCutoff: String) async throws {
        let source = try await follower.open(
            AndroidCommand(
                executable: adbPath,
                arguments: ["-s", serial, "logcat", "-v", "threadtime", "-T", logcatCutoff,
                            "-b", "crash", "-b", "main", "-b", "system", "-s"]
                    + AndroidCrashLogReader.logcatFilter,
                outputLimitBytes: LogBackfillLimits.maximumAggregateRawBytes,
            ),
            maximumLineBytes: LogBackfillLimits.maximumRawLineBytes,
            bufferCapacity: LogFollowLimits.maximumBufferedEvents,
        )
        streamTask = Task { [weak self] in
            let parser = AndroidLogBackfillParser()
            do {
                for try await event in source.events {
                    guard case let .line(raw) = event, case let .entry(entry) = parser.parseFollowLine(raw) else {
                        continue
                    }
                    await self?.read(entry)
                }
                await self?.ended(error: nil)
            } catch {
                await self?.ended(error: error)
            }
            await source.close()
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        streamTask?.cancel()
        flushTask?.cancel()
        dropboxTask?.cancel()
        continuation.finish()
    }

    private func read(_ entry: LogEntry) {
        guard !stopped else { return }
        let evidence = reader.read(entry, at: Date())
        publish(evidence)
        // An ANR leaves the process alive: no death schedules the read, so the declaration does.
        if AndroidCrashLogReader.anrDeclaredProcess(entry) != nil { scheduleDropboxReads(Self.anrDropboxReadDelays) }
        flushTask?.cancel()
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.flushAfterQuietSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.flushQuiet()
        }
    }

    private func flushQuiet() {
        publish(reader.flush(at: Date()))
    }

    private func publish(_ evidence: [CrashEvidence]) {
        for item in evidence {
            continuation.yield(item)
            switch item {
            case .processExited, .logSignal: scheduleDropboxReads()
            case .processStarted, .processEnded, .systemReport: break
            }
        }
    }

    private func ended(error: (any Error)?) {
        guard !stopped else { return }
        publish(reader.flush(at: Date()))
        if let error {
            AndroidCrashCaptureLog.logger.debug(
                "Android crash log stream ended",
                ["device": .id(serial), "error": .error(error)]
            )
        }
        stopped = true
        dropboxTask?.cancel()
        flushTask?.cancel()
        // The monitor reopens the watch (backoff) when the stream ends.
        if let error { continuation.finish(throwing: error) } else { continuation.finish() }
    }

    /// Reads close together are one read.
    static let dropboxReadCoalescing: TimeInterval = 1

    /// Every death gets its full window of reads; reads that fall within a second of one already
    /// pending are that read.
    private func scheduleDropboxReads(_ delays: [Double] = AndroidCrashWatcher.dropboxReadDelays) {
        guard !stopped else { return }
        let now = Date()
        let earliest = dropboxDeadlines.first
        for delay in delays {
            let at = now.addingTimeInterval(delay)
            if !dropboxDeadlines.contains(where: { abs($0.timeIntervalSince(at)) < Self.dropboxReadCoalescing }) {
                dropboxDeadlines.append(at)
            }
        }
        dropboxDeadlines.sort()
        // The loop sleeps toward its earliest read: wake it only when an earlier one arrived.
        guard dropboxTask == nil || dropboxDeadlines.first != earliest else { return }
        dropboxTask?.cancel()
        dropboxTask = Task { [weak self] in
            while !Task.isCancelled, let next = await self?.nextDropboxDeadline() {
                let wait = next.timeIntervalSinceNow
                if wait > 0 {
                    do {
                        try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    } catch {
                        // An earlier read replaced this loop; the deadlines stay for it.
                        return
                    }
                }
                guard !Task.isCancelled else { return }
                await self?.readDueDropbox()
            }
        }
    }

    /// The next pending read; with none, the loop ends.
    private func nextDropboxDeadline() -> Date? {
        guard !stopped, let next = dropboxDeadlines.first else {
            dropboxTask = nil
            return nil
        }
        return next
    }

    private func readDueDropbox() async {
        let now = Date()
        dropboxDeadlines.removeAll { $0 <= now }
        await readDropbox()
    }

    private func readDropbox() async {
        guard !stopped else { return }
        // Only the days a fresh report can carry (a minute back, for a death just before
        // midnight): the whole dropbox can be megabytes, and these reads repeat after each death.
        let now = Date()
        let days = Set([now.addingTimeInterval(-60), now].map { AndroidDropboxParser.day($0, timeZone: timeZone) })
        var reports: [CrashSystemReport] = []
        do {
            for day in days.sorted() {
                reports += try await AndroidCrashWatcher.dropboxReports(
                    serial: serial,
                    adbPath: adbPath,
                    timeZone: timeZone,
                    day: day,
                    commandExecutor: commandExecutor
                )
            }
        } catch {
            AndroidCrashCaptureLog.logger.debug(
                "Dropbox read failed",
                ["device": .id(serial), "error": .error(error)]
            )
            return
        }
        for report in reports where !seenReports.contains(report.systemReportID)
            && !AndroidCrashLogReader.isTrailHelper(.systemReport(report, discovery: .live))
        {
            // What was there before the watch began is history, read by `history`: the watch
            // starts with those ids in `seenReports` (no clock compare: the guest's can drift).
            seenReports.insert(report.systemReportID)
            continuation.yield(.systemReport(report, discovery: .live))
        }
    }

    /// Dropbox's crash reports: all of them, or one device-local day's (`YYYY-MM-DD`).
    static func dropboxReports(
        serial: String,
        adbPath: String,
        timeZone: TimeZone,
        day: String? = nil,
        commandExecutor: any AndroidCommandExecuting
    ) async throws -> [CrashSystemReport] {
        // One call; per tag, an unwrapped base64 line (see `AndroidDropboxParser.dumpScript`).
        let result = try await commandExecutor.run(
            AndroidCommand(
                executable: adbPath,
                arguments: ["-s", serial, "shell", AndroidDropboxParser.dumpScript(day: day)],
                outputLimitBytes: 24 * 1_024 * 1_024, // 16 MiB of dump, as base64
            ),
            timeoutNanoseconds: 20_000_000_000
        )
        guard result.termination.succeeded else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not read the Android device's dropbox.",
                retryable: true,
                details: [
                    .init(key: "serial", value: serial),
                    .init(key: "stderr", value: String(result.standardError.prefix(4_096))),
                ]
            )
        }
        let capturedAt = Date()
        return AndroidDropboxParser.tagDumps(result.standardOutput).flatMap { tag, dump in
            AndroidDropboxParser().parse(dump, tag: tag, timeZone: timeZone, capturedAt: capturedAt)
        }
    }

    /// `date +%s.%3N; date +%z` on the guest: the logcat start fence and the device's offset,
    /// from the device's own clock.
    static func guestClock(
        serial: String,
        adbPath: String,
        commandExecutor: any AndroidCommandExecuting
    ) async throws -> (cutoff: String, timeZone: TimeZone) {
        let result = try await commandExecutor.run(
            AndroidCommand(
                executable: adbPath,
                arguments: ["-s", serial, "shell", "date +%s.%3N; date +%z"],
                outputLimitBytes: 64 * 1_024,
            ),
            timeoutNanoseconds: 10_000_000_000
        )
        let lines = result.standardOutput.split(whereSeparator: \.isNewline).map(String.init)
        guard result.termination.succeeded, lines.count >= 2,
              let cutoff = AndroidLogcatTime.cutoffEpoch(guestDateOutput: lines[0], lookbackSeconds: 1),
              let zone = timeZone(offset: lines[1])
        else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not read the Android device's clock.",
                retryable: true,
                details: [.init(key: "serial", value: serial), .init(key: "output", value: String(result.standardOutput.prefix(256)))]
            )
        }
        return (cutoff, zone)
    }

    /// `-0300` / `+0530`.
    static func timeZone(offset text: String) -> TimeZone? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.count == 5, let sign = value.first, sign == "+" || sign == "-",
              let hours = Int(value.dropFirst().prefix(2)), let minutes = Int(value.suffix(2))
        else { return nil }
        return TimeZone(secondsFromGMT: (hours * 3_600 + minutes * 60) * (sign == "-" ? -1 : 1))
    }
}

package extension AndroidToolsBacking {
    func watch(_ target: CrashWatchTarget) async throws -> CrashEvidenceSubscription {
        let (serial, adbPath) = try await crashTarget(target)
        let clock = try await AndroidCrashWatcher.guestClock(serial: serial, adbPath: adbPath, commandExecutor: commandExecutor)
        let (events, continuation) = AsyncThrowingStream<CrashEvidence, any Error>
            .makeStream(bufferingPolicy: .bufferingOldest(256))
        // Reports already in dropbox are history, read by `history`.
        let known = try await Set(
            AndroidCrashWatcher.dropboxReports(
                serial: serial,
                adbPath: adbPath,
                timeZone: clock.timeZone,
                commandExecutor: commandExecutor
            ).map(\.systemReportID)
        )
        let watcher = AndroidCrashWatcher(
            serial: serial,
            adbPath: adbPath,
            timeZone: clock.timeZone,
            knownReports: known,
            commandExecutor: commandExecutor,
            follower: AndroidSubprocessLogFollower(),
            continuation: continuation
        )
        try await watcher.start(logcatCutoff: clock.cutoff)
        continuation.onTermination = { @Sendable _ in
            Task { await watcher.stop() }
        }
        return CrashEvidenceSubscription(events: events, close: { await watcher.stop() })
    }

    func history(_ target: CrashWatchTarget) async throws -> [CrashSystemReport] {
        let (serial, adbPath) = try await crashTarget(target)
        let clock = try await AndroidCrashWatcher.guestClock(serial: serial, adbPath: adbPath, commandExecutor: commandExecutor)
        return try await AndroidCrashWatcher.dropboxReports(
            serial: serial,
            adbPath: adbPath,
            timeZone: clock.timeZone,
            commandExecutor: commandExecutor
        )
        // Trail's own helpers are restarted by the Runtime: never the user's crashes, live or old.
        .filter { !AndroidCrashLogReader.isTrailHelper(.systemReport($0, discovery: .history)) }
        .sorted { $0.occurredAt < $1.occurredAt }
    }

    private func crashTarget(_ target: CrashWatchTarget) async throws -> (serial: String, adbPath: String) {
        guard target.deviceID.namespace == namespace, let adbExecutablePath else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Android crash watcher cannot serve this device.",
                details: [.init(key: "deviceId", value: target.deviceID.rawValue)],
                causes: [.hostTransportUnavailable]
            )
        }
        let instance = try await crashWatchInstance(for: target.deviceID)
        return (instance.serial, adbExecutablePath)
    }
}
