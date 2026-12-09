import Foundation
import Subprocess
import TrailRuntime

package typealias AndroidApplicationContextLineStream =
    AsyncThrowingStream<String, any Error>

package struct AndroidApplicationContextEventStream: Sendable {
    package let lines: AndroidApplicationContextLineStream
    private let cancelOperation: @Sendable () -> Void

    package init(
        lines: AndroidApplicationContextLineStream,
        cancel: @escaping @Sendable () -> Void
    ) {
        self.lines = lines
        cancelOperation = cancel
    }

    package func cancel() {
        cancelOperation()
    }
}

package protocol AndroidApplicationContextEventStreamOpening: Sendable {
    func open(_ command: AndroidCommand) -> AndroidApplicationContextEventStream
}

/// Cross-host line stream of one long-lived `adb` command (the ActivityManager `logcat`, the App
/// Data `inotifyd`) backed by swift-subprocess. Cancelling the returned sequence cancels the owning
/// task; swift-subprocess then runs the configured teardown sequence and reaps `adb`, including the
/// process group on POSIX hosts.
package struct AndroidSubprocessApplicationContextEventStreamOpener:
    AndroidApplicationContextEventStreamOpening
{
    /// Names the stream in its errors ("The \(streamName) event buffer overflowed.").
    private let streamName: String
    /// Lines held for a consumer that is behind.
    private let bufferLimit: Int
    /// Whether a line the full buffer drops fails the stream (the ActivityManager replays its
    /// events, so a lost one is a wrong state) or is let go (a "read again" signal, where the
    /// newest lines say as much).
    private let failsOnOverflow: Bool

    package init(
        streamName: String = "Android application-context",
        bufferLimit: Int = 64,
        failsOnOverflow: Bool = true
    ) {
        self.streamName = streamName
        self.bufferLimit = bufferLimit
        self.failsOnOverflow = failsOnOverflow
    }

    /// swift-subprocess's DispatchIO backend completes a read only once the requested length is
    /// read (or at EOF). The filtered `logcat` writes a few short lines a minute, so a page-sized
    /// read held every ActivityManager event until 16 KB had piled up: the context never heard a
    /// launch or a kill and lived on its heartbeat pulls (measured: `eventCount` 0).
    /// A one-byte read keeps the stream live, as `AndroidLogFollower` does; `lines()` frames them.
    static var readSize: Int {
        #if os(macOS)
            1
        #else
            4 * 1_024
        #endif
    }

    package func open(_ command: AndroidCommand) -> AndroidApplicationContextEventStream {
        let pair = AndroidApplicationContextLineStream.makeStream(
            bufferingPolicy: .bufferingNewest(bufferLimit)
        )
        let streamName = streamName
        let failsOnOverflow = failsOnOverflow
        let task = Task {
                do {
                    var options = PlatformOptions()
                    #if os(Windows)
                    options.teardownSequence = [
                        .gracefulShutDown(allowedDurationToNextStep: .seconds(1))
                    ]
                    #else
                    options.processGroupID = 0
                    options.teardownSequence = [
                        .send(signal: .interrupt, allowedDurationToNextStep: .seconds(1)),
                        .gracefulShutDown(allowedDurationToNextStep: .seconds(1)),
                    ]
                    #endif

                    SpawnLedger.shared.recordStart(
                        executable: command.executable,
                        arguments: command.arguments
                    )
                    let outcome = try await Subprocess.run(
                        .name(command.executable),
                        arguments: Arguments(command.arguments),
                        environment: Environment.inherit,
                        platformOptions: options,
                        preferredBufferSize: Self.readSize
                    ) { _, output in
                        for try await line in output.lines() {
                            try Task.checkCancellation()
                            switch pair.continuation.yield(line) {
                            case .enqueued:
                                break
                            case .dropped:
                                guard failsOnOverflow else { break }
                                throw TrailError(
                                    code: .hostTransportUnavailable,
                                    message: "The \(streamName) event buffer overflowed.",
                                    retryable: true
                                )
                            case .terminated:
                                throw CancellationError()
                            @unknown default:
                                throw TrailError(
                                    code: .internal,
                                    message: "The \(streamName) event buffer returned an unknown state."
                                )
                            }
                        }
                    }
                    guard outcome.terminationStatus.isSuccess else {
                        throw TrailError(
                            code: .hostTransportUnavailable,
                            message: "The \(streamName) event stream ended unexpectedly.",
                            retryable: true,
                            details: [
                                .init(
                                    key: "termination",
                                    value: String(describing: outcome.terminationStatus)
                                )
                            ]
                        )
                    }
                    pair.continuation.finish()
                } catch is CancellationError {
                    pair.continuation.finish()
                } catch let error as TrailError {
                    pair.continuation.finish(throwing: error)
                } catch {
                    pair.continuation.finish(throwing: TrailError(
                        code: .hostTransportUnavailable,
                        message: "The \(streamName) event stream failed.",
                        retryable: true,
                        details: [
                            .init(key: "causeType", value: String(reflecting: type(of: error)))
                        ]
                    ))
                }
        }
        pair.continuation.onTermination = { @Sendable _ in task.cancel() }
        return AndroidApplicationContextEventStream(lines: pair.stream) {
            task.cancel()
            pair.continuation.finish()
        }
    }
}

package actor AndroidApplicationContextProvider {
    static let processListMarker = "--trail-process-list--"
    /// One round trip: the activity stack, then every process name (`ps` without a header).
    package static let reconcileScript =
        "dumpsys activity activities; echo '\(processListMarker)'; ps -A -o NAME="

    static func splitReconcileOutput(_ output: String) -> (activities: String, processes: String?) {
        guard let range = output.range(of: processListMarker) else { return (output, nil) }
        return (String(output[..<range.lowerBound]), String(output[range.upperBound...]))
    }

    package static let logcatArguments = [
        "logcat",
        "-T",
        "1",
        "-v",
        "brief",
        "ActivityTaskManager:I",
        "ActivityManager:I",
        "*:S",
    ]

    private let serial: String
    private let adbPath: String
    private let commandExecutor: any AndroidCommandExecuting
    private let eventStreamOpener: any AndroidApplicationContextEventStreamOpening
    private let clock: any RuntimeClock
    private let generation: UInt64
    private var sequence: UInt64 = 0
    private var foregroundApplicationID: String?
    /// The apps ActivityManager has been seen start and die since the observer opened.
    private var running = AndroidRunningApplications()
    /// The last surface reported, re-sent when only what runs changed.
    private var lastSurface: ApplicationSurface = .unknown
    private let userResolver = AndroidDeviceUserResolver()
    private var launcherResolutionAttempted = false
    private var launcherApplicationID: String?
    private var observerTask: Task<Void, Never>?
    private var observerTaskID: UUID?
    private var observerSourceCancellation: (@Sendable () -> Void)?
    private var observerContinuation: ApplicationContextObservationStream.Continuation?
    /// A system window the activity stack does not report covers the screen (the keyguard of a
    /// physical device): while set, every observation is `.systemUI(owner:)`, never the app
    /// underneath.
    private var systemOverlayOwner: String?

    package init(
        serial: String,
        adbPath: String,
        commandExecutor: any AndroidCommandExecuting = AndroidSubprocessCommandExecutor(),
        eventStreamOpener: any AndroidApplicationContextEventStreamOpening =
            AndroidSubprocessApplicationContextEventStreamOpener(),
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        generation: UInt64
    ) {
        self.serial = serial
        self.adbPath = adbPath
        self.commandExecutor = commandExecutor
        self.eventStreamOpener = eventStreamOpener
        self.clock = clock
        self.generation = generation
    }

    package func observe() throws -> ApplicationContextObservationStream {
        if observerTask != nil {
            throw TrailError(
                code: .claimConflict,
                message: "The Android application-context observer is already running."
            )
        }
        let source = eventStreamOpener.open(AndroidCommand(
            executable: adbPath,
            arguments: ["-s", serial] + Self.logcatArguments
        ))
        let pair = ApplicationContextObservationStream.makeStream(
            bufferingPolicy: .bufferingNewest(16)
        )
        let observerID = UUID()
        let consumer = Task { [weak self] in
            do {
                for try await line in source.lines {
                    try Task.checkCancellation()
                    guard let self else { return }
                    await self.consume(line, continuation: pair.continuation)
                }
                if Task.isCancelled {
                    pair.continuation.finish()
                } else {
                    pair.continuation.finish(throwing: TrailError(
                        code: .hostTransportUnavailable,
                        message: "The ActivityManager event stream ended.",
                        retryable: true
                    ))
                }
            } catch is CancellationError {
                pair.continuation.finish()
            } catch let error as TrailError {
                pair.continuation.finish(throwing: error)
            } catch {
                pair.continuation.finish(throwing: TrailError(
                    code: .hostTransportUnavailable,
                    message: "The ActivityManager event stream failed.",
                    retryable: true,
                    details: [
                        .init(key: "causeType", value: String(reflecting: type(of: error)))
                    ]
                ))
            }
            await self?.observerDidFinish(observerID)
        }
        observerTask = consumer
        observerTaskID = observerID
        observerSourceCancellation = source.cancel
        observerContinuation = pair.continuation
        pair.continuation.onTermination = { @Sendable _ in consumer.cancel() }
        return pair.stream
    }

    package func stop() async {
        guard let observerTask else { return }
        self.observerTask = nil
        observerTaskID = nil
        let cancelSource = observerSourceCancellation
        observerSourceCancellation = nil
        observerContinuation = nil
        cancelSource?()
        observerTask.cancel()
        await observerTask.value
    }

    private func observerDidFinish(_ observerID: UUID) {
        guard observerTaskID == observerID else { return }
        observerTask = nil
        observerTaskID = nil
        observerSourceCancellation = nil
        observerContinuation = nil
    }

    /// Sets or clears the system window over the screen (see `systemOverlayOwner`). A change
    /// is pushed to a live observer at once. Cleared, the screen under it is read again: what
    /// ActivityManager said while the window was up (its own system UI events) is not the app.
    package func setSystemOverlay(owner: String?) async {
        guard systemOverlayOwner != owner else { return }
        systemOverlayOwner = owner
        guard let observerContinuation else { return }
        guard owner == nil else {
            emit(lastSurface, continuation: observerContinuation)
            return
        }
        do {
            let observation = try await reconcile()
            observerContinuation.yield(observation)
        } catch {
            AndroidLog.applications.debug(
                "android_context_overlay_clear_reconcile_failed serial=\(serial, privacy: .private) error=\(error: error)"
            )
            emit(lastSurface, continuation: observerContinuation)
        }
    }

    /// The device rebooted inside the Session: nothing it knew of the foreground holds.
    package func deviceRebooted() {
        foregroundApplicationID = nil
        running = AndroidRunningApplications()
        lastSurface = .unknown
    }

    package func reconcile() async throws -> ApplicationContextObservation {
        let result = try await commandExecutor.run(
            AndroidCommand(
                executable: adbPath,
                arguments: ["-s", serial, "shell", Self.reconcileScript]
            ),
            timeoutNanoseconds: 10_000_000_000
        )
        guard result.termination.succeeded else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not reconcile the foreground Android application.",
                retryable: true,
                details: [
                    .init(key: "termination", value: String(describing: result.termination))
                ]
            )
        }
        let (activities, processes) = Self.splitReconcileOutput(result.standardOutput)
        // The process list is the whole record at this instant: an app absent from it does not
        // run, even when this provider never saw it start or die.
        if let processes {
            running.reset(running: AndroidActivityManagerLineParser.applicationIDs(inProcessList: processes))
        }
        var surface = AndroidActivityManagerLineParser.dumpsysSurface(activities)
        if case let .application(applicationID) = surface,
           applicationID == (try await resolvedLauncherApplicationID())
        {
            surface = .home
        }
        // Right after a force-stop the activity stack still lists the dead app as resumed for a
        // moment (measured ~2 s on Android 36); the process list read with it already knows.
        if processes != nil, case let .application(applicationID) = surface,
           running.state?.isRunning(applicationID) == false
        {
            surface = .unknown
        }
        updateForegroundApplication(for: surface)
        lastSurface = surface
        return try nextObservation(surface: surface)
    }

    private func resolvedLauncherApplicationID() async throws -> String? {
        if launcherResolutionAttempted { return launcherApplicationID }
        let user = await userResolver.current(
            adbPath: adbPath, serial: serial, executor: commandExecutor
        )
        let result = try await commandExecutor.run(
            AndroidCommand(
                executable: adbPath,
                arguments: ["-s", serial] + AndroidShellCommand(
                    ["cmd", "package", "resolve-activity"] + user.words + [
                        "--brief",
                        "-a", "android.intent.action.MAIN",
                        "-c", "android.intent.category.HOME",
                    ]
                ).adbArguments
            ),
            timeoutNanoseconds: 10_000_000_000
        )
        guard result.termination.succeeded else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not resolve the Android Home application.",
                retryable: true,
                details: [
                    .init(key: "termination", value: String(describing: result.termination))
                ]
            )
        }
        guard let resolved = AndroidActivityManagerLineParser.launcherApplicationID(
            result.standardOutput
        ) else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Home application could not be identified.",
                retryable: true
            )
        }
        launcherApplicationID = resolved
        launcherResolutionAttempted = true
        return launcherApplicationID
    }

    private func consume(
        _ line: String,
        continuation: ApplicationContextObservationStream.Continuation
    ) {
        guard let event = AndroidActivityManagerLineParser.event(line) else { return }
        // Only a change to an app already known to run (or to have died) is reported: the
        // system starts and kills its own processes all the time.
        guard let runChanged = running.apply(event) else { return }
        let surface: ApplicationSurface
        switch event {
        case .started:
            // A process start says nothing of the screen.
            guard runChanged else { return }
            surface = lastSurface
        case let .foreground(applicationID):
            foregroundApplicationID = applicationID
            surface = .application(applicationID)
        case .home:
            foregroundApplicationID = nil
            surface = .home
        case let .systemUI(owner):
            // System UI is an overlay. Keep the underlying package only for filtering a later
            // exit event; the emitted surface remains explicit and never masquerades as an app.
            surface = .systemUI(owner: owner)
        case let .exited(applicationID):
            // The death of an app behind the screen still changes what runs.
            guard foregroundApplicationID == applicationID || runChanged else { return }
            guard foregroundApplicationID == applicationID else {
                emit(lastSurface, continuation: continuation)
                return
            }
            foregroundApplicationID = nil
            // An exit proves that the previous app is gone, but not whether Home or another app
            // is now frontmost. The next explicit push (or heartbeat pull) resolves the surface.
            surface = .unknown
        }
        emit(surface, continuation: continuation)
    }

    private func emit(
        _ surface: ApplicationSurface,
        continuation: ApplicationContextObservationStream.Continuation
    ) {
        lastSurface = surface
        do {
            switch continuation.yield(try nextObservation(surface: surface)) {
            case .enqueued:
                break
            case .dropped:
                continuation.finish(throwing: TrailError(
                    code: .hostTransportUnavailable,
                    message: "The Android application-context observation buffer overflowed.",
                    retryable: true
                ))
            case .terminated:
                break
            @unknown default:
                continuation.finish(throwing: TrailError(
                    code: .internal,
                    message: "The application-context observation buffer returned an unknown state."
                ))
            }
        } catch {
            continuation.finish(throwing: error)
        }
    }

    private func updateForegroundApplication(for surface: ApplicationSurface) {
        switch surface {
        case let .application(applicationID):
            foregroundApplicationID = applicationID
        case .home, .unknown:
            foregroundApplicationID = nil
        case .systemUI:
            break
        }
    }

    private func nextObservation(surface: ApplicationSurface) throws
        -> ApplicationContextObservation
    {
        sequence &+= 1
        return try ApplicationContextObservation(
            surface: systemOverlayOwner.map { .systemUI(owner: $0) } ?? surface,
            runState: running.state,
            homeApplicationID: launcherApplicationID,
            generation: generation,
            sequence: sequence,
            observedAtMonotonicNanoseconds: clock.now()
        )
    }
}

package enum AndroidActivityManagerLineParser {
    package enum Event: Sendable, Hashable {
        case foreground(String)
        /// ActivityManager started the app's process (`Start proc`), in front or not.
        case started(String)
        case exited(String)
        case home
        case systemUI(String)
    }

    private static let systemUIPackages: Set<String> = [
        "com.android.systemui",
        "com.google.android.permissioncontroller",
        "com.android.permissioncontroller",
        "com.android.packageinstaller",
    ]

    private static let startExpression = expression(
        #"START u0 \{[^}]*\bcmp=([A-Za-z0-9._]+)\/([A-Za-z0-9._$]*)"#
    )
    private static let homeExpression = expression(
        #"cat=\[android\.intent\.category\.HOME\]"#
    )
    private static let displayedExpression = expression(
        #"Displayed ([A-Za-z0-9._]+)\/([A-Za-z0-9._$]*)"#
    )
    private static let startProcessExpression = expression(
        #"Start proc \d+:([A-Za-z0-9._]+)(?::[A-Za-z0-9._]+)?\/"#
    )
    private static let killingExpression = expression(
        #"Killing (\d+):([A-Za-z0-9._]+)\/"#
    )
    private static let diedExpression = expression(
        #"Force removing ActivityRecord\{(\S+)\s+u\d+\s+([A-Za-z0-9._]+)\/"#
    )
    private static let resumedExpression = expression(
        #"(?:topResumedActivity|mResumedActivity|ResumedActivity)\s*[:=]\s*ActivityRecord\{([^\s]+)\s+u\d+\s+([^\s/]+)\/[^\s}]*"#
    )

    package static func event(_ line: String) -> Event? {
        if let values = captures(killingExpression, in: line), values.count == 2 {
            return .exited(values[1])
        }
        if let values = captures(diedExpression, in: line), values.count == 2 {
            return .exited(values[1])
        }
        if let values = captures(startProcessExpression, in: line), values.count == 1 {
            return .started(values[0])
        }
        if let values = captures(startExpression, in: line), values.count == 2 {
            if matches(homeExpression, in: line) { return .home }
            return classify(applicationID: values[0])
        }
        if let values = captures(displayedExpression, in: line), values.count == 2 {
            return classify(applicationID: values[0])
        }
        return nil
    }

    package static func replay(_ lines: [String]) -> ApplicationSurface {
        var foregroundApplicationID: String?
        var surface: ApplicationSurface = .unknown
        for line in lines {
            guard let event = event(line) else { continue }
            switch event {
            case let .foreground(applicationID):
                foregroundApplicationID = applicationID
                surface = .application(applicationID)
            case .home:
                foregroundApplicationID = nil
                surface = .home
            case let .systemUI(owner):
                surface = .systemUI(owner: owner)
            case .started:
                break
            case let .exited(applicationID):
                if foregroundApplicationID == applicationID {
                    foregroundApplicationID = nil
                    surface = .unknown
                }
            }
        }
        return surface
    }

    /// Process names from `ps -A -o NAME=`, as application IDs: `com.app:remote` is `com.app`;
    /// kernel threads (`[kworker/…]`) and native daemons are kept, harmless as IDs no app has.
    package static func applicationIDs(inProcessList output: String) -> Set<String> {
        Set(output.split(whereSeparator: \.isNewline).compactMap { line in
            let name = line.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.hasPrefix("[") else { return nil }
            return String(name.split(separator: ":", maxSplits: 1)[0])
        })
    }

    package static func dumpsysSurface(_ output: String) -> ApplicationSurface {
        guard !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .unknown
        }
        guard let values = captures(resumedExpression, in: output), values.count == 2 else {
            return .home
        }
        return surface(applicationID: values[1])
    }

    package static func launcherApplicationID(_ output: String) -> String? {
        output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last(where: { line in
                guard let separator = line.firstIndex(of: "/") else { return false }
                return separator != line.startIndex
            })
            .flatMap { line in
                guard let separator = line.firstIndex(of: "/") else { return nil }
                let applicationID = String(line[..<separator])
                return applicationID.isEmpty ? nil : applicationID
            }
    }

    private static func classify(applicationID: String) -> Event {
        systemUIPackages.contains(applicationID)
            ? .systemUI(applicationID)
            : .foreground(applicationID)
    }

    private static func surface(applicationID: String) -> ApplicationSurface {
        systemUIPackages.contains(applicationID)
            ? .systemUI(owner: applicationID)
            : .application(applicationID)
    }

    private static func expression(_ pattern: String) -> NSRegularExpression {
        // All patterns are compile-time constants covered by parser tests.
        try! NSRegularExpression(pattern: pattern)
    }

    private static func matches(_ expression: NSRegularExpression, in text: String) -> Bool {
        expression.firstMatch(
            in: text,
            range: NSRange(text.startIndex..., in: text)
        ) != nil
    }

    private static func captures(
        _ expression: NSRegularExpression,
        in text: String
    ) -> [String]? {
        guard let match = expression.firstMatch(
            in: text,
            range: NSRange(text.startIndex..., in: text)
        ) else { return nil }
        var values: [String] = []
        values.reserveCapacity(max(0, match.numberOfRanges - 1))
        for index in 1..<match.numberOfRanges {
            guard let range = Range(match.range(at: index), in: text) else { return nil }
            values.append(String(text[range]))
        }
        return values
    }
}

/// The apps ActivityManager was seen start and die. The logcat stream starts at the observer's
/// open (`-T 1`), so the record is never complete: an app it never saw is not known either way.
/// Measured on Android 36: `am force-stop` logs `Killing <pid>:<package>/…` and then
/// `Force removing ActivityRecord{… <package>/…}`; a cold start logs `Start proc <pid>:<package>/…`.
struct AndroidRunningApplications: Sendable, Equatable {
    private(set) var running: Set<String> = []
    private(set) var ended: Set<String> = []
    /// A process list was read: an app absent from `running` does not run.
    private(set) var complete = false
    /// Apps seen in front: only their death is worth an observation, not a system process's.
    private(set) var followed: Set<String> = []

    var state: ApplicationRunState? {
        !complete && running.isEmpty && ended.isEmpty
            ? nil
            : ApplicationRunState(running: running, ended: ended, complete: complete)
    }

    /// A process list read now replaces what the events told.
    mutating func reset(running processes: Set<String>) {
        ended.formUnion(running.subtracting(processes))
        ended.subtract(processes)
        running = processes
        complete = true
    }

    /// Applies `event`. Returns whether a known app's run changed, `false` when the event is not
    /// about running, and `nil` for a process the record does not follow (a system process).
    mutating func apply(_ event: AndroidActivityManagerLineParser.Event) -> Bool? {
        switch event {
        case let .foreground(applicationID):
            let changed = !running.contains(applicationID)
            running.insert(applicationID)
            ended.remove(applicationID)
            followed.insert(applicationID)
            return changed
        case let .started(applicationID):
            // A relaunch of an app seen die is reported; any other start only keeps a complete
            // record true, without an observation.
            if ended.remove(applicationID) != nil {
                running.insert(applicationID)
                return true
            }
            guard complete else { return nil }
            running.insert(applicationID)
            return false
        case let .exited(applicationID):
            let wasRunning = running.remove(applicationID) != nil
            ended.insert(applicationID)
            return wasRunning && followed.contains(applicationID)
        case .home, .systemUI:
            return false
        }
    }
}
