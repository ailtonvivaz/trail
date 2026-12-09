import Foundation
import TrailIOSShared
import TrailLogging
import TrailIOSSimulator
import TrailRuntime
import TrailTools

extension IOSSimulatorToolsProvider: LogsToolProvider {
    /// Reads a bounded, finite unified-log backfill for the Session's Simulator.
    ///
    /// Application scope is intentionally all-or-nothing: without a current host PID,
    /// there is no truthful `log show` predicate for the requested bundle. The provider
    /// therefore returns `application_not_running` rather than silently broadening the
    /// request to a device-wide read.
    public func readLogBackfill(
        _ request: LogBackfillRequest,
        for context: ToolSessionContext
    ) async throws -> LogBackfillProviderPayload {
        try Task.checkCancellation()
        try requireIOSSimulator(context)

        var arguments = [
            "simctl", "spawn", context.deviceID.nativeIdentifier,
            "log", "show", "--style", "ndjson",
            "--last", "\(request.lookbackSeconds)s",
            "--info", "--debug",
        ]
        if case .application = request.scope {
            guard let applicationID = request.applicationID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Application-scoped log backfill requires an application identifier.",
                    details: [.init(key: "field", value: "applicationId")]
                )
            }
            let processID = try await resolveApplicationProcessID(
                applicationID: applicationID,
                context: context
            )
            arguments.append(contentsOf: ["--predicate", "processID == \(processID)"])
        }

        let tail: SimulatorTailLineResult
        let maxLineBytes = effectiveMaximumLogLineBytes
        do {
            tail = try await commandExecutor.runTailLines(
                SimulatorCommand(
                    executable: configuration.xcrunPath,
                    arguments: arguments,
                    outputLimitBytes: LogBackfillLimits.maximumAggregateRawBytes
                ),
                maxLines: effectiveRawTailCapacity(for: request),
                maxLineBytes: maxLineBytes,
                stderrLimitBytes: effectiveStandardErrorLimitBytes,
                timeoutNanoseconds: effectiveLogBackfillTimeoutNanoseconds
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw nativeReadError(
                error,
                operation: "log backfill",
                deviceID: context.deviceID
            )
        }

        guard tail.termination.succeeded else {
            debugNativeFailure(
                operation: "log backfill",
                deviceID: context.deviceID,
                standardError: tail.standardError
            )
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not read logs from the iOS Simulator.",
                retryable: true,
                details: [.init(key: "deviceId", value: context.deviceID.rawValue)]
            )
        }

        if !tail.standardError.isEmpty {
            debugNativeFailure(
                operation: "log backfill diagnostic",
                deviceID: context.deviceID,
                standardError: tail.standardError
            )
        }
        return IOSLogBackfillParser().parse(
            retainedLines: tail.retainedLines,
            request: request,
            maxLineBytes: maxLineBytes,
            tailDiscardedLineCount: tail.discardedLineCount
        )
    }

    public func followLogs(
        _ request: LogFollowRequest,
        for context: ToolSessionContext
    ) async throws -> LogFollowProviderSubscription {
        try Task.checkCancellation()
        try requireIOSSimulator(context)

        // `--level info`: without it `log stream` drops `Logger.info`. Not `debug`: the live
        // stream carries debug lines the store never keeps (thousands a second of CFBundle strings
        // and User Defaults while an app launches or Trail reads its accessibility), and the follow
        // fell minutes behind them (seen live). Console.app leaves debug out by default too.
        var arguments = [
            "simctl", "spawn", context.deviceID.nativeIdentifier,
            "log", "stream", "--style", "ndjson", "--level", "info",
        ]
        let applicationScoped = request.scope == .application
        if applicationScoped, let applicationID = request.applicationID {
            let processID = try await resolveApplicationProcessID(
                applicationID: applicationID,
                context: context
            )
            // The app's executable outlives a relaunch, its pid does not: following the image keeps
            // the follow on the app after it is relaunched. The pid is the fallback.
            if let image = await applicationImage(applicationID: applicationID, context: context) {
                arguments.append(contentsOf: ["--predicate", image.predicate])
            } else {
                arguments.append(contentsOf: ["--predicate", "processID == \(processID)"])
            }
        }

        let source: IOSSimulatorLogLineSource
        do {
            source = try await logFollower.open(
                SimulatorCommand(
                    executable: configuration.xcrunPath,
                    arguments: arguments,
                    outputLimitBytes: LogBackfillLimits.maximumAggregateRawBytes
                ),
                maximumLineBytes: effectiveMaximumLogLineBytes,
                bufferCapacity: LogFollowLimits.maximumBufferedEvents
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw nativeReadError(error, operation: "log follow", deviceID: context.deviceID)
        }

        let (events, continuation) = AsyncThrowingStream<
            LogFollowProviderEvent,
            any Error
        >.makeStream(bufferingPolicy: .bufferingOldest(LogFollowLimits.maximumBufferedEvents))
        let state = IOSSimulatorLogFollowMappingState(source: source)
        let mappingTask = Task {
            var emitter = IOSSimulatorLogProviderEmitter(continuation: continuation)
            do {
                let parser = IOSLogBackfillParser()
                for try await event in source.events {
                    try Task.checkCancellation()
                    switch event {
                    case let .line(raw):
                        switch parser.parseFollowLine(
                            raw,
                            maximumRawLineBytes: effectiveMaximumLogLineBytes
                        ) {
                        case let .entry(entry):
                            emitter.emit(.entry(entry))
                        case .ignored:
                            continue
                        case .malformed:
                            emitter.emit(.dropped(try LogFollowDrop(
                                count: 1,
                                reason: .malformedSourceLine
                            )))
                        case .oversized:
                            emitter.emit(.dropped(try LogFollowDrop(
                                count: 1,
                                reason: .oversizedSourceLine
                            )))
                        }
                    case let .dropped(count, reason):
                        let mappedReason: LogFollowDropReason = switch reason {
                        case .bufferOverflow: .bufferOverflow
                        case .oversizedLine: .oversizedSourceLine
                        }
                        emitter.emit(.dropped(try LogFollowDrop(
                            count: count,
                            reason: mappedReason
                        )))
                    }
                }
                emitter.finish()
            } catch is CancellationError {
                emitter.finish()
            } catch {
                emitter.finish(throwing: nativeReadError(
                    error,
                    operation: "log follow",
                    deviceID: context.deviceID
                ))
            }
        }
        await state.install(mappingTask)
        return LogFollowProviderSubscription(
            events: events,
            close: { await state.close() }
        )
    }

    /// The app's executable as the unified log names it: the process name and the end of its
    /// image path (`…/Name.app/Executable`), stable across relaunches and reinstalls.
    struct ApplicationImage: Equatable {
        let bundleDirectory: String
        let executable: String

        var predicate: String {
            "process == \(Self.quoted(executable)) AND processImagePath ENDSWITH \(Self.quoted("/\(bundleDirectory)/\(executable)"))"
        }

        /// An NSPredicate string literal.
        static func quoted(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
    }

    /// Reads the app's bundle (`simctl get_app_container … app`) and its `CFBundleExecutable`; nil,
    /// logged, when either cannot be read (the caller follows the pid instead).
    func applicationImage(applicationID: String, context: ToolSessionContext) async -> ApplicationImage? {
        do {
            let result = try await commandExecutor.run(
                SimulatorCommand(
                    executable: configuration.xcrunPath,
                    arguments: ["simctl", "get_app_container", context.deviceID.nativeIdentifier, applicationID, "app"],
                    outputLimitBytes: 64 * 1_024
                ),
                timeoutNanoseconds: effectiveLaunchctlTimeoutNanoseconds
            )
            let path = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            guard result.termination.succeeded, !path.isEmpty else {
                debugNativeFailure(
                    operation: "application log image lookup",
                    deviceID: context.deviceID,
                    standardError: result.standardError
                )
                return nil
            }
            let bundle = URL(fileURLWithPath: path, isDirectory: true)
            let data = try Data(contentsOf: bundle.appendingPathComponent("Info.plist"))
            let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            guard let executable = info?["CFBundleExecutable"] as? String, !executable.isEmpty else {
                IOSSimulatorToolsLog.native.debug("The app's Info.plist names no executable; following its pid")
                return nil
            }
            return ApplicationImage(bundleDirectory: bundle.lastPathComponent, executable: executable)
        } catch {
            IOSSimulatorToolsLog.native.debug(
                "Could not read the app's executable; following its pid: \(String(describing: type(of: error)), privacy: .private)"
            )
            return nil
        }
    }

    func resolveApplicationProcessID(
        applicationID: String,
        context: ToolSessionContext
    ) async throws -> Int {
        let result: SimulatorCommandResult
        do {
            result = try await commandExecutor.run(
                SimulatorCommand(
                    executable: configuration.xcrunPath,
                    arguments: [
                        "simctl", "spawn", context.deviceID.nativeIdentifier,
                        "launchctl", "list",
                    ],
                    outputLimitBytes: 4 * 1_024 * 1_024
                ),
                timeoutNanoseconds: effectiveLaunchctlTimeoutNanoseconds
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw nativeReadError(
                error,
                operation: "application log target lookup",
                deviceID: context.deviceID
            )
        }

        guard result.termination.succeeded else {
            debugNativeFailure(
                operation: "application log target lookup",
                deviceID: context.deviceID,
                standardError: result.standardError
            )
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not inspect applications in the iOS Simulator.",
                retryable: true,
                details: [.init(key: "deviceId", value: context.deviceID.rawValue)]
            )
        }

        if !result.standardError.isEmpty {
            debugNativeFailure(
                operation: "application log target lookup diagnostic",
                deviceID: context.deviceID,
                standardError: result.standardError
            )
        }

        guard let processID = IOSLogBackfillParser.applicationProcessID(
            in: result.standardOutput,
            applicationID: applicationID
        ) else {
            throw TrailError(
                code: .applicationNotRunning,
                message: "The requested application is not running in the iOS Simulator.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "scope", value: LogBackfillScope.application.rawValue),
                    .init(key: "applicationId", value: applicationID),
                ]
            )
        }
        return processID
    }

    private func effectiveRawTailCapacity(for request: LogBackfillRequest) -> Int {
        let maximum = IOSSimulatorToolsPolicy.maximumRawLogTailCapacity
        // `log show --style ndjson` can append both its own acquisition notice and the
        // `{count,finished}` terminal control line. Keep two additional raw slots so a
        // policy equal to the accepted-entry limit cannot evict a real final entry before
        // the parser discards those two implementation records.
        let controlSlots = 2
        let minimumWithControlRecords = request.limit <= maximum - controlSlots
            ? request.limit + controlSlots
            : maximum
        let configured = min(maximum, max(1, policy.rawLogTailCapacity))
        return max(minimumWithControlRecords, configured)
    }

    var effectiveMaximumLogLineBytes: Int {
        min(
            LogBackfillLimits.maximumRawLineBytes,
            max(1, policy.maxLogLineBytes)
        )
    }

    private var effectiveStandardErrorLimitBytes: Int {
        min(64 * 1_024, max(1, policy.standardErrorLimitBytes))
    }

    private var effectiveLaunchctlTimeoutNanoseconds: UInt64 {
        max(1, policy.launchctlTimeoutNanoseconds)
    }

    private var effectiveLogBackfillTimeoutNanoseconds: UInt64 {
        max(1, policy.logBackfillTimeoutNanoseconds)
    }

    func requireIOSSimulator(_ context: ToolSessionContext) throws {
        guard context.deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator Tools provider cannot serve this device namespace.",
                details: [
                    .init(key: "providerId", value: providerID),
                    .init(key: "expectedNamespace", value: namespace.rawValue),
                    .init(key: "actualNamespace", value: context.deviceID.namespace.rawValue),
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "sessionId", value: context.sessionID),
                ]
            )
        }
    }

    func nativeReadError(
        _ error: Error,
        operation: String,
        deviceID: DeviceID
    ) -> TrailError {
        if let error = error as? TrailError, error.code == .cancelled {
            IOSSimulatorToolsLog.native.debug(
                "iOS Simulator \(operation, privacy: .private) was cancelled for \(deviceID, privacy: .public); cause=\(error: error)"
            )
            return TrailError(
                code: .cancelled,
                message: "Reading iOS Simulator logs was cancelled.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        if let error = error as? TrailError, error.code == .timeout {
            IOSSimulatorToolsLog.native.debug(
                "iOS Simulator \(operation, privacy: .private) timed out for \(deviceID, privacy: .public); cause=\(error: error)"
            )
            return TrailError(
                code: .timeout,
                message: "Reading iOS Simulator logs exceeded its deadline.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }

        IOSSimulatorToolsLog.native.debug(
            "iOS Simulator \(operation, privacy: .private) failed for \(deviceID, privacy: .public); type=\(error: error), cause=\(error: error)"
        )
        return TrailError(
            code: .hostTransportUnavailable,
            message: "Could not read logs from the iOS Simulator.",
            retryable: true,
            details: [.init(key: "deviceId", value: deviceID.rawValue)]
        )
    }

    private func debugNativeFailure(
        operation: String,
        deviceID: DeviceID,
        standardError: String
    ) {
        IOSSimulatorToolsLog.native.debug(
            "iOS Simulator \(operation, privacy: .private) failed for \(deviceID, privacy: .public); stderr=\(standardError, privacy: .private)"
        )
    }

}

private struct IOSSimulatorLogProviderEmitter {
    private let continuation: AsyncThrowingStream<
        LogFollowProviderEvent,
        any Error
    >.Continuation
    private var pendingOverflowCount = 0
    private var terminated = false

    init(
        continuation: AsyncThrowingStream<LogFollowProviderEvent, any Error>.Continuation
    ) {
        self.continuation = continuation
    }

    mutating func emit(_ event: LogFollowProviderEvent) {
        guard !terminated else { return }
        if pendingOverflowCount > 0 {
            let drop: LogFollowDrop
            do {
                drop = try LogFollowDrop(count: pendingOverflowCount, reason: .bufferOverflow)
            } catch {
                IOSSimulatorToolsLog.native.debug(
                    "Failed to construct a parsed log overflow event; cause=\(error: error)"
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
                return
            @unknown default:
                return
            }
        }

        switch continuation.yield(event) {
        case .enqueued:
            break
        case .dropped:
            pendingOverflowCount = pendingOverflowCount == Int.max
                ? Int.max
                : pendingOverflowCount + 1
        case .terminated:
            terminated = true
        @unknown default:
            break
        }
    }

    mutating func finish(throwing error: (any Error)? = nil) {
        guard !terminated else { return }
        if pendingOverflowCount > 0 {
            let drop: LogFollowDrop
            do {
                drop = try LogFollowDrop(count: pendingOverflowCount, reason: .bufferOverflow)
            } catch {
                IOSSimulatorToolsLog.native.debug(
                    "Failed to construct a final parsed log overflow event; cause=\(error: error)"
                )
                terminated = true
                continuation.finish(throwing: error)
                return
            }
            if case .dropped = continuation.yield(.dropped(drop)) {
                terminated = true
                continuation.finish(throwing: error ?? TrailError(
                    code: .hostTransportUnavailable,
                    message: "The parsed log overflow could not be delivered.",
                    retryable: true
                ))
                return
            }
        }
        terminated = true
        continuation.finish(throwing: error)
    }
}

private actor IOSSimulatorLogFollowMappingState {
    private let source: IOSSimulatorLogLineSource
    private var task: Task<Void, Never>?
    private var closed = false

    init(source: IOSSimulatorLogLineSource) {
        self.source = source
    }

    func install(_ task: Task<Void, Never>) async {
        if closed {
            task.cancel()
            await source.close()
            await task.value
        } else {
            self.task = task
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        let task = self.task
        self.task = nil
        task?.cancel()
        await source.close()
        await task?.value
    }
}

enum IOSSimulatorToolsLog {
    static let native = TrailLogger(.ios, "logs")
}
