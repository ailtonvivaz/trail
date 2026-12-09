import TrailAndroidShared
import TrailRuntime
import TrailTools

package enum AndroidLogsDefaults {
    /// How often the follow's boot fence re-reads the instance with no device-list change: only
    /// the net under adb tracking, which may be away.
    package static let logFollowFenceSafetyInterval: Duration = .seconds(30)
}

package extension AndroidToolsBacking {
    func readLogBackfill(
        _ request: LogBackfillRequest,
        for context: ToolSessionContext,
    ) async throws -> LogBackfillProviderPayload {
        try Task.checkCancellation()
        try validate(context)
        let instance = try await requireInstance(for: context)

        var arguments = [
            "-s", instance.serial,
            "logcat", "-d", "-v", "threadtime",
        ]
        if case .application = request.scope {
            guard let applicationID = request.applicationID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Application-scoped Android logs require an application identifier.",
                    details: [.init(key: "field", value: "applicationId")],
                )
            }
            guard let processID = try await resolveAndroidApplicationPID(
                applicationID,
                instance: instance,
                context: context,
            ) else {
                throw applicationNotRunning(applicationID: applicationID, context: context)
            }
            arguments.append("--pid=\(processID)")
        }
        let cutoff = try await resolveLogcatCutoff(
            lookbackSeconds: request.lookbackSeconds,
            instance: instance,
            context: context,
        )
        // `logcat -t <epoch>` is the device-native time fence documented by the Emulator's
        // logcat. The public entry limit remains a separate post-parse bound so headers and
        // continuation lines do not consume result slots.
        arguments.append(contentsOf: [
            "-t", cutoff,
        ])

        let result = try await runObservabilityADB(
            arguments,
            operation: "logs.backfill",
            deviceID: context.deviceID,
        )
        guard result.termination.succeeded else {
            debugNativeTermination(
                operation: "logs.backfill",
                result: result,
                deviceID: context.deviceID,
            )
            throw nativeObservabilityFailure(
                operation: "logs.backfill",
                deviceID: context.deviceID,
            )
        }
        if !result.standardError.isEmpty {
            AndroidObservabilityLog.native.debug(
                "Android log backfill completed with a native diagnostic.",
                [
                    "device": .public(context.deviceID),
                    "stderr": .private(String(result.standardError.prefix(4096))),
                ]
            )
        }
        let payload = AndroidLogBackfillParser().parse(result.standardOutput, request: request)
        try Task.checkCancellation()
        try await confirmInstance(instance, for: context)
        try Task.checkCancellation()
        return payload
    }

    func followLogs(
        _ request: LogFollowRequest,
        for context: ToolSessionContext,
    ) async throws -> LogFollowProviderSubscription {
        try Task.checkCancellation()
        try validate(context)
        let instance = try await requireInstance(for: context)

        var arguments = [
            "-s", instance.serial,
            "logcat", "-v", "threadtime", "-T", "1",
        ]
        if case .application = request.scope {
            guard let applicationID = request.applicationID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Application-scoped Android logs require an application identifier.",
                    details: [.init(key: "field", value: "applicationId")],
                )
            }
            guard let processID = try await resolveAndroidApplicationPID(
                applicationID,
                instance: instance,
                context: context,
            ) else {
                throw applicationNotRunning(applicationID: applicationID, context: context)
            }
            // The app's uid outlives a relaunch, its pid does not: following by uid keeps the
            // follow on the app after it is relaunched (B2b). The pid is the fallback.
            if let userID = try await resolveAndroidProcessUID(processID, instance: instance, context: context) {
                arguments.append("--uid=\(userID)")
            } else {
                arguments.append("--pid=\(processID)")
            }
        }
        guard let adbExecutablePath else {
            throw nativeObservabilityFailure(
                operation: "logs.follow",
                deviceID: context.deviceID,
            )
        }

        let source = try await AndroidSubprocessLogFollower(
            terminationTimeoutNanoseconds: policy.streamTerminationTimeoutNanoseconds,
        ).open(
            AndroidCommand(
                executable: adbExecutablePath,
                arguments: arguments,
                outputLimitBytes: LogBackfillLimits.maximumAggregateRawBytes,
            ),
            maximumLineBytes: LogBackfillLimits.maximumRawLineBytes,
            bufferCapacity: LogFollowLimits.maximumBufferedEvents,
        )
        return await makeLogFollowSubscription(
            source: source,
            context: context,
            bootFenceMonitor: {
                try await self.monitorLogFollowBootFence(instance: instance, context: context)
            },
        )
    }

    func makeLogFollowSubscription(
        source: AndroidLogLineSource,
        context: ToolSessionContext,
        bootFenceMonitor: @escaping @Sendable () async throws -> Void,
    ) async -> LogFollowProviderSubscription {
        let pair = AsyncThrowingStream<
            LogFollowProviderEvent,
            any Error
        >.makeStream(bufferingPolicy: .bufferingOldest(LogFollowLimits.maximumBufferedEvents))
        let state = AndroidLogFollowMappingState(source: source)
        let mappingTask = Task {
            var emitter = AndroidLogProviderEmitter(continuation: pair.continuation)
            do {
                let parser = AndroidLogBackfillParser()
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        do {
                            try await bootFenceMonitor()
                        } catch is CancellationError {
                            return
                        } catch {
                            // Closing the owned source wakes an idle `for await` and reaps adb
                            // before the typed fence error is published to the consumer.
                            await source.close()
                            throw error
                        }
                    }

                    do {
                        for try await event in source.events {
                            try Task.checkCancellation()
                            switch event {
                            case let .line(line):
                                switch parser.parseFollowLine(line) {
                                case let .entry(entry): emitter.emit(.entry(entry))
                                case .ignored: continue
                                case .malformed:
                                    try emitter.emit(.dropped(LogFollowDrop(
                                        count: 1,
                                        reason: .malformedSourceLine,
                                    )))
                                case .oversized:
                                    try emitter.emit(.dropped(LogFollowDrop(
                                        count: 1,
                                        reason: .oversizedSourceLine,
                                    )))
                                }
                            case let .dropped(count, reason):
                                let mapped: LogFollowDropReason = switch reason {
                                case .bufferOverflow: .bufferOverflow
                                case .oversizedLine: .oversizedSourceLine
                                }
                                try emitter.emit(.dropped(LogFollowDrop(
                                    count: count,
                                    reason: mapped,
                                )))
                            }
                        }
                    } catch {
                        group.cancelAll()
                        try await group.waitForAll()
                        throw error
                    }

                    group.cancelAll()
                    try await group.waitForAll()
                }
                emitter.finish()
            } catch is CancellationError {
                emitter.finish()
            } catch let error as TrailError {
                emitter.finish(throwing: error)
            } catch {
                AndroidObservabilityLog.native.debug(
                    "Android log follow mapping failed.",
                    [
                        "device": .public(context.deviceID),
                        "error.type": .type(of: error),
                    ]
                )
                emitter.finish(throwing: nativeObservabilityFailure(
                    operation: "logs.follow",
                    deviceID: context.deviceID,
                ))
            }
        }
        await state.install(mappingTask)
        pair.continuation.onTermination = { @Sendable _ in
            Task { await state.close() }
        }
        return LogFollowProviderSubscription(
            events: pair.stream,
            close: { await state.close() },
        )
    }

    func monitorLogFollowBootFence(
        instance: AndroidRunningInstance,
        context: ToolSessionContext,
        changes: AsyncStream<Void>? = nil,
        safetyInterval: Duration = AndroidLogsDefaults.logFollowFenceSafetyInterval,
    ) async throws {
        let (wakes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let signals = changes ?? deviceChanges()
        let forwarder = Task {
            for await _ in signals { continuation.yield() }
        }
        let safety = Task {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: safetyInterval)
                } catch {
                    return // Cancelled: the follow ended.
                }
                continuation.yield()
            }
        }
        defer {
            forwarder.cancel()
            safety.cancel()
            continuation.finish()
        }
        try Task.checkCancellation()
        try await confirmInstance(instance, for: context)
        for await _ in wakes {
            try Task.checkCancellation()
            try await confirmInstance(instance, for: context)
        }
        try Task.checkCancellation()
    }

    func resolveAndroidApplicationPID(
        _ applicationID: String,
        instance: AndroidRunningInstance,
        context: ToolSessionContext,
    ) async throws -> Int? {
        let result = try await runObservabilityADB(
            ["-s", instance.serial] + AndroidShellCommand("pidof", .value(applicationID)).adbArguments,
            operation: "application.pid",
            deviceID: context.deviceID,
            outputLimitBytes: 64 * 1024,
        )
        guard result.termination.succeeded else {
            if !result.standardError.isEmpty {
                AndroidObservabilityLog.native.debug(
                    "Android application PID lookup failed natively.",
                    [
                        "device": .public(context.deviceID),
                        "app": .hash(applicationID),
                        "stderr": .private(String(result.standardError.prefix(4096))),
                    ]
                )
                throw nativeObservabilityFailure(
                    operation: "application.pid",
                    deviceID: context.deviceID,
                )
            }
            AndroidObservabilityLog.native.debug(
                "Android application PID lookup found no running process.",
                [
                    "device": .public(context.deviceID),
                    "app": .hash(applicationID),
                ]
            )
            return nil
        }
        guard let first = result.standardOutput.split(whereSeparator: \Character.isWhitespace).first,
              let processID = Int(first), processID > 0
        else {
            AndroidObservabilityLog.native.debug(
                "Android application PID lookup returned no positive PID.",
                [
                    "device": .public(context.deviceID),
                    "app": .hash(applicationID),
                ]
            )
            return nil
        }
        return processID
    }

    /// The uid of a running process (`/proc/<pid>` belongs to it), or nil when it cannot be read or
    /// logcat cannot follow by uid (`--uid` exists from Android 12, API 31; older logcat rejects it).
    func resolveAndroidProcessUID(
        _ processID: Int,
        instance: AndroidRunningInstance,
        context: ToolSessionContext,
    ) async throws -> Int? {
        guard try await logcatFollowsByUID(instance: instance, context: context) else { return nil }
        let result: AndroidCommandResult
        do {
            result = try await runObservabilityADB(
                ["-s", instance.serial]
                    + AndroidShellCommand("stat", "-c", "%u", .value("/proc/\(processID)")).adbArguments,
                operation: "application.uid",
                deviceID: context.deviceID,
                outputLimitBytes: 4 * 1024,
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            AndroidObservabilityLog.native.debug(
                "Android application uid lookup could not run; following by pid.",
                ["device": .public(context.deviceID), "error.type": .type(of: error)]
            )
            return nil
        }
        guard result.termination.succeeded,
              let userID = Int(result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)),
              userID > 0
        else {
            AndroidObservabilityLog.native.debug(
                "Android application uid lookup failed; following by pid.",
                [
                    "device": .public(context.deviceID),
                    "stderr": .private(String(result.standardError.prefix(1024))),
                ]
            )
            return nil
        }
        return userID
    }

    private func logcatFollowsByUID(
        instance: AndroidRunningInstance,
        context: ToolSessionContext,
    ) async throws -> Bool {
        let result: AndroidCommandResult
        do {
            result = try await runObservabilityADB(
                ["-s", instance.serial, "shell", "getprop", "ro.build.version.sdk"],
                operation: "logs.sdk",
                deviceID: context.deviceID,
                outputLimitBytes: 1024,
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            AndroidObservabilityLog.native.debug(
                "Android SDK level lookup could not run; following by pid.",
                ["device": .public(context.deviceID), "error.type": .type(of: error)]
            )
            return false
        }
        guard result.termination.succeeded,
              let level = Int(result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            AndroidObservabilityLog.native.debug(
                "Android SDK level lookup failed; following by pid.",
                ["device": .public(context.deviceID)]
            )
            return false
        }
        guard level >= 31 else {
            AndroidObservabilityLog.native.debug(
                "Android logcat before API 31 has no --uid; following by pid.",
                ["device": .public(context.deviceID), "sdk": .public(level)]
            )
            return false
        }
        return true
    }

    private func resolveLogcatCutoff(
        lookbackSeconds: Int,
        instance: AndroidRunningInstance,
        context: ToolSessionContext,
    ) async throws -> String {
        let result = try await runObservabilityADB(
            ["-s", instance.serial, "shell", "date", "+%s.%3N"],
            operation: "logs.clock",
            deviceID: context.deviceID,
            outputLimitBytes: 64 * 1024,
        )
        guard result.termination.succeeded else {
            debugNativeTermination(
                operation: "logs.clock",
                result: result,
                deviceID: context.deviceID,
            )
            throw nativeObservabilityFailure(
                operation: "logs.clock",
                deviceID: context.deviceID,
            )
        }
        guard let cutoff = AndroidLogcatTime.cutoffEpoch(
            guestDateOutput: result.standardOutput,
            lookbackSeconds: lookbackSeconds,
        ) else {
            AndroidObservabilityLog.native.debug(
                "Android guest clock did not provide the epoch precision required by logcat.",
                [
                    "device": .public(context.deviceID),
                    "lookback.s": .public(lookbackSeconds),
                ]
            )
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Android cannot represent the requested log lookback window.",
                details: [
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "operation", value: "logs.backfill"),
                    .init(key: "lookbackSeconds", value: String(lookbackSeconds)),
                ],
            )
        }
        if !result.standardError.isEmpty {
            AndroidObservabilityLog.native.debug(
                "Android guest clock completed with a native diagnostic.",
                [
                    "device": .public(context.deviceID),
                    "stderr": .private(String(result.standardError.prefix(4096))),
                ]
            )
        }
        return cutoff
    }

    private func applicationNotRunning(
        applicationID: String,
        context: ToolSessionContext,
    ) -> TrailError {
        TrailError(
            code: .applicationNotRunning,
            message: "The requested application is not running on the Android device.",
            retryable: true,
            details: [
                .init(key: "deviceId", value: context.deviceID.rawValue),
                .init(key: "applicationId", value: applicationID),
            ],
        )
    }

    private func debugNativeTermination(
        operation: String,
        result: AndroidCommandResult,
        deviceID: DeviceID,
    ) {
        AndroidObservabilityLog.native.debug(
            "Android observability command exited unsuccessfully.",
            [
                "device": .public(deviceID),
                "operation": .private(operation),
                "termination": .private(String(describing: result.termination)),
                "stderr": .private(String(result.standardError.prefix(4096))),
            ]
        )
    }
}

private actor AndroidLogFollowMappingState {
    private let source: AndroidLogLineSource
    private var task: Task<Void, Never>?
    private var cleanupTask: Task<Void, Never>?

    init(source: AndroidLogLineSource) {
        self.source = source
    }

    func install(_ task: Task<Void, Never>) async {
        if cleanupTask != nil {
            task.cancel()
            await source.close()
            await task.value
        } else {
            self.task = task
        }
    }

    func close() async {
        if let cleanupTask {
            await cleanupTask.value
            return
        }
        let task = task
        self.task = nil
        let source = source
        let cleanupTask = Task {
            task?.cancel()
            await source.close()
            await task?.value
        }
        self.cleanupTask = cleanupTask
        await cleanupTask.value
    }
}

struct AndroidLogProviderEmitter {
    private let continuation: AsyncThrowingStream<
        LogFollowProviderEvent,
        any Error
    >.Continuation
    private var pendingOverflowCount = 0
    private var terminated = false

    init(
        continuation: AsyncThrowingStream<LogFollowProviderEvent, any Error>.Continuation,
    ) {
        self.continuation = continuation
    }

    mutating func emit(_ event: LogFollowProviderEvent) {
        guard !terminated else { return }
        flushPendingOverflowIfPossible()
        guard !terminated else { return }
        switch continuation.yield(event) {
        case .enqueued:
            break
        case .dropped:
            let weight: Int = switch event {
            case .entry: 1
            case let .dropped(drop): drop.count
            }
            pendingOverflowCount = saturatedSum(pendingOverflowCount, weight)
        case .terminated:
            terminated = true
        @unknown default:
            break
        }
    }

    mutating func finish(throwing error: (any Error)? = nil) {
        guard !terminated else { return }
        flushPendingOverflowIfPossible()
        guard !terminated else { return }
        if pendingOverflowCount > 0 {
            terminated = true
            continuation.finish(throwing: error ?? TrailError(
                code: .hostTransportUnavailable,
                message: "The Android log follow buffer overflow could not be delivered.",
                retryable: true,
            ))
            return
        }
        terminated = true
        continuation.finish(throwing: error)
    }

    private func saturatedSum(_ left: Int, _ right: Int) -> Int {
        guard right > 0 else { return left }
        return left > Int.max - right ? Int.max : left + right
    }

    private mutating func flushPendingOverflowIfPossible() {
        guard pendingOverflowCount > 0 else { return }
        let drop: LogFollowDrop
        do {
            drop = try LogFollowDrop(count: pendingOverflowCount, reason: .bufferOverflow)
        } catch {
            AndroidObservabilityLog.native.debug(
                "Android log follow could not construct an overflow marker.",
                ["error.type": .type(of: error)]
            )
            terminated = true
            continuation.finish(throwing: error)
            return
        }
        switch continuation.yield(.dropped(drop)) {
        case .enqueued:
            pendingOverflowCount = 0
        case .dropped:
            return
        case .terminated:
            terminated = true
        @unknown default:
            return
        }
    }
}
