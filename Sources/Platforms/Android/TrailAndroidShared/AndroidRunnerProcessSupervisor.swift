import Foundation
import TrailRuntime

package struct AndroidRunnerAbsenceReport: Sendable, Hashable {
    package let hostProcessTerminal: Bool
    package let forceStopSucceeded: Bool
    package let guestProcessAbsent: Bool

    package var resourceAbsenceProven: Bool {
        hostProcessTerminal && guestProcessAbsent
    }
}

package actor AndroidRunnerProcessSupervisor {
    private static let absencePollIntervalNanoseconds: UInt64 = 50_000_000

    private struct Entry: Sendable {
        let request: AndroidRunnerLaunchRequest
        let process: any AndroidRunnerRunningProcess
    }

    private let processExecutor: any AndroidRunnerProcessExecuting
    private let commandExecutor: any AndroidCommandExecuting
    private let clock: any RuntimeClock
    private let userResolver = AndroidDeviceUserResolver()
    private var entriesBySerial: [String: Entry] = [:]

    package init(
        processExecutor: any AndroidRunnerProcessExecuting =
            AndroidSubprocessRunnerProcessExecutor(),
        commandExecutor: any AndroidCommandExecuting = AndroidSubprocessCommandExecutor(),
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) {
        self.processExecutor = processExecutor
        self.commandExecutor = commandExecutor
        self.clock = clock
    }

    /// Starts exactly one supervised `adb shell am instrument` process per emulator serial.
    /// An identical repeated request returns the live handle; a different generation/identity
    /// must first stop the old session instead of silently replacing it.
    package func start(
        _ request: AndroidRunnerLaunchRequest
    ) throws -> any AndroidRunnerRunningProcess {
        if let existing = entriesBySerial[request.serial] {
            guard existing.request == request else {
                throw AndroidRunnerProcessError.conflictingLaunch(
                    SafeDiagnostic(
                        code: "android_runner_launch_conflict",
                        message: "A different Android Runner launch is already supervised for this device.",
                        fields: [.init(key: "serial", value: request.serial)]
                    )
                )
            }
            return existing.process
        }

        let process = processExecutor.start(request.command)
        entriesBySerial[request.serial] = Entry(request: request, process: process)
        let serial = request.serial
        let identity = process.identity
        Task {
            await process.waitUntilTerminal()
            self.removeTerminalProcess(serial: serial, identity: identity)
            await Self.logOutcome(of: process, serial: serial)
        }
        return process
    }

    private enum TerminationKind: String, CaseIterable, Sendable {
        case exited
        case signaled
    }

    /// Formats the log line for a Runner instrumentation outcome: closed cause and termination
    /// status are public so release logs say why a generation ended without exposing private text.
    package static func outcomeLogMessage(
        serial: String,
        result: AndroidCommandResult
    ) -> (level: TrailLogLevel, message: TrailLogMessage, reason: AndroidRunnerExitReason) {
        let outcome = AndroidRunnerInstrumentationOutcome(output: result.standardOutput)
        let reason = outcome.exitReason(
            termination: result.termination,
            standardError: result.standardError
        )
        let (terminationKind, terminationStatus): (TerminationKind, Int32) = switch result.termination {
        case let .exited(code): (.exited, code)
        case let .signaled(signal): (.signaled, signal)
        }
        let message: TrailLogMessage =
            "android_runner_instrumentation_ended serial=\(serial, privacy: .id) reason=\(reason, privacy: .public) termination=\(terminationKind, privacy: .public) status=\(terminationStatus, privacy: .public) code=\(outcome.code ?? "none", privacy: .private) closed=\(outcome.closed ?? "none", privacy: .private) errorType=\(outcome.errorType ?? "none", privacy: .private) message=\(outcome.message ?? "none", privacy: .private)"
        let level: TrailLogLevel = (reason == .closedCleanly || reason == .signaled) ? .debug : .notice
        return (level, message, reason)
    }

    /// Says how the Runner's instrumentation ended. The Runner reports why it closed only in the result
    /// `am instrument -w` prints, so a generation that ends on its own would otherwise leave no trace.
    private static func logOutcome(of process: any AndroidRunnerRunningProcess, serial: String) async {
        do {
            let result = try await process.wait()
            let formatted = outcomeLogMessage(serial: serial, result: result)
            if formatted.level == .notice {
                AndroidLog.runner.notice(formatted.message)
            } else {
                AndroidLog.runner.debug(formatted.message)
            }
        } catch {
            AndroidLog.runner.debug(
                "android_runner_instrumentation_outcome_unreadable serial=\(serial, privacy: .id) error=\(error: error)"
            )
        }
    }

    @discardableResult
    package func stop(serial: String) async -> Bool {
        guard let entry = entriesBySerial.removeValue(forKey: serial) else { return true }
        _ = await entry.process.terminate()
        return true
    }

    /// Stops the host-side `adb` child, force-stops the guest package, then proves no package
    /// process remains. A transport failure is an error, never evidence of absence.
    package func stopAndProveAbsence(
        adbPath: String,
        serial: String,
        guestSerial: String? = nil,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidRunnerAbsenceReport {
        // The host process is keyed by the serial the generation launched with; the guest
        // commands may ride another route of the same device (recovery after a cable pull).
        let guestSerial = guestSerial ?? serial
        let deadline = Self.addingClamped(timeoutNanoseconds, to: clock.now())
        let hostProcessTerminal = await stop(serial: serial)
        let user = await userResolver.current(
            adbPath: adbPath, serial: guestSerial, executor: commandExecutor
        )
        let forceStop = try await runADB(
            adbPath: adbPath,
            arguments: ["-s", guestSerial] + AndroidShellCommand(
                ["am", "force-stop"] + user.words
                    + [.value(AndroidRunnerLaunchRequest.runnerApplicationID)]
            ).adbArguments,
            timeoutNanoseconds: remainingNanoseconds(until: deadline),
            operation: "force-stop"
        )

        let guestProcessAbsent = try await pollGuestProcessAbsence(
            adbPath: adbPath,
            serial: guestSerial,
            deadline: deadline
        )

        return AndroidRunnerAbsenceReport(
            hostProcessTerminal: hostProcessTerminal,
            forceStopSucceeded: forceStop.termination.succeeded,
            guestProcessAbsent: guestProcessAbsent
        )
    }

    private func removeTerminalProcess(serial: String, identity: UUID) {
        guard entriesBySerial[serial]?.process.identity == identity else { return }
        entriesBySerial.removeValue(forKey: serial)
    }

    private func runADB(
        adbPath: String,
        arguments: [String],
        timeoutNanoseconds: UInt64,
        operation: String
    ) async throws -> AndroidCommandResult {
        do {
            return try await commandExecutor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: arguments,
                    outputLimitBytes: 64 * 1_024
                ),
                timeoutNanoseconds: timeoutNanoseconds
            )
        } catch {
            throw AndroidRunnerProcessError.absenceUnproven(
                SafeDiagnostic(
                    code: "android_runner_absence_transport_unavailable",
                    message: "ADB was unavailable while proving Android Runner process absence.",
                    fields: [
                        .init(key: "serial", value: arguments.count > 1 ? arguments[1] : "unknown"),
                        .init(key: "operation", value: operation),
                        .init(key: "causeType", value: String(reflecting: type(of: error))),
                    ]
                )
            )
        }
    }

    private func pollGuestProcessAbsence(
        adbPath: String,
        serial: String,
        deadline: UInt64
    ) async throws -> Bool {
        while clock.now() < deadline {
            let processProbe = try await runADB(
                adbPath: adbPath,
                arguments: [
                    "-s", serial, "shell", "pidof",
                    AndroidRunnerLaunchRequest.runnerApplicationID,
                ],
                timeoutNanoseconds: remainingNanoseconds(until: deadline),
                operation: "pidof"
            )
            let probeOutput = processProbe.standardOutput.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            let probeError = processProbe.standardError.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            switch processProbe.termination {
            case .exited(0) where probeError.isEmpty:
                if probeOutput.isEmpty { return true }
            case .exited(1) where probeOutput.isEmpty && probeError.isEmpty:
                return true
            case .exited, .signaled:
                throw AndroidRunnerProcessError.absenceUnproven(
                    SafeDiagnostic(
                        code: "android_runner_absence_probe_failed",
                        message: "ADB could not prove Android Runner process absence.",
                        fields: [
                            .init(key: "serial", value: serial),
                            .init(key: "operation", value: "pidof"),
                        ]
                    )
                )
            }

            let now = clock.now()
            guard now < deadline else { break }
            try await clock.sleep(
                untilMonotonicNanoseconds: min(
                    Self.addingClamped(Self.absencePollIntervalNanoseconds, to: now),
                    deadline
                )
            )
        }
        return false
    }

    private func remainingNanoseconds(until deadline: UInt64) -> UInt64 {
        let now = clock.now()
        return deadline > now ? deadline - now : 0
    }

    private static func addingClamped(_ value: UInt64, to base: UInt64) -> UInt64 {
        let (result, overflow) = base.addingReportingOverflow(value)
        return overflow ? .max : result
    }
}

/// Closed classification of how a Runner instrumentation process ended, safe for release logs.
package enum AndroidRunnerExitReason: String, CaseIterable, Sendable, Equatable {
    /// The Runner closed its generation cleanly (`closed=true`).
    case closedCleanly = "closed_cleanly"
    /// The installed Runner rejected `buildIdentity` or `artifactGeneration` (another Trail's build).
    case buildMismatch = "build_mismatch"
    /// The installed Runner rejected its launch arguments.
    case invalidArguments = "invalid_arguments"
    /// The Runner closed after a private protocol violation.
    case protocolError = "protocol_error"
    /// The Runner closed because an input action's outcome became unknown.
    case inputOutcomeUnknown = "input_outcome_unknown"
    /// `am instrument` could not find the Runner package or instrumentation component.
    case instrumentationMissing = "instrumentation_missing"
    /// Android reported that the Runner process crashed (`shortMsg=Process crashed.` / native crash).
    case processCrashed = "process_crashed"
    /// The Runner ended with an uncaught exception (`closed=false`).
    case runnerException = "runner_exception"
    /// The host `adb` child was terminated by a signal (normal teardown or external kill).
    case signaled = "signaled"
    /// The process exited without reporting an instrumentation outcome (force-stop, adb drop).
    case exitedWithoutOutcome = "exited_without_outcome"
}

/// The result `am instrument -w` prints when the Runner's instrumentation finishes: its result code and
/// the keys the Runner puts in its result bundle (`closed`, and on failure `errorType` and `message`).
package struct AndroidRunnerInstrumentationOutcome: Sendable, Equatable {
    package let code: String?
    package let closed: String?
    package let errorType: String?
    package let message: String?
    package let shortMessage: String?
    package let instrumentationFailed: Bool

    package init(
        code: String?,
        closed: String?,
        errorType: String?,
        message: String?,
        shortMessage: String? = nil,
        instrumentationFailed: Bool = false
    ) {
        self.code = code
        self.closed = closed
        self.errorType = errorType
        self.message = message
        self.shortMessage = shortMessage
        self.instrumentationFailed = instrumentationFailed
    }

    package init(output: String) {
        var results: [String: String] = [:]
        var code: String?
        var instrumentationFailed = false
        for line in output.split(whereSeparator: \.isNewline) {
            if line.contains("INSTRUMENTATION_FAILED:")
                || line.contains("Unable to find instrumentation info")
            {
                instrumentationFailed = true
            }
            if let value = Self.value(of: line, after: "INSTRUMENTATION_CODE:") {
                code = value
            } else if let entry = Self.value(of: line, after: "INSTRUMENTATION_RESULT:"),
                      let separator = entry.firstIndex(of: "=")
            {
                results[String(entry[..<separator])] = String(entry[entry.index(after: separator)...])
            }
        }
        self.init(
            code: code,
            closed: results["closed"],
            errorType: results["errorType"],
            message: results["message"],
            shortMessage: results["shortMsg"],
            instrumentationFailed: instrumentationFailed
        )
    }

    /// Maps the parsed instrumentation output and process termination into a closed public reason.
    package func exitReason(
        termination: AndroidCommandTermination,
        standardError: String = ""
    ) -> AndroidRunnerExitReason {
        if closed == "true" {
            return .closedCleanly
        }
        if instrumentationFailed
            || standardError.contains("INSTRUMENTATION_FAILED:")
            || standardError.contains("Unable to find instrumentation info")
            || shortMessage?.contains("Unable to find instrumentation info") == true
        {
            return .instrumentationMissing
        }
        if errorType == "java.lang.IllegalArgumentException" {
            if let message,
               message.contains("buildIdentity") || message.contains("artifactGeneration")
            {
                return .buildMismatch
            }
            return .invalidArguments
        }
        if errorType?.hasSuffix("RunnerProtocolException") == true {
            return .protocolError
        }
        if errorType?.hasSuffix("RunnerInputOutcomeUnknownException") == true {
            return .inputOutcomeUnknown
        }
        if let shortMessage,
           shortMessage.localizedCaseInsensitiveContains("Process crashed")
               || shortMessage.localizedCaseInsensitiveContains("Native crash")
        {
            return .processCrashed
        }
        if closed == "false" || errorType != nil {
            return .runnerException
        }
        switch termination {
        case .signaled: return .signaled
        case .exited: return .exitedWithoutOutcome
        }
    }

    private static func value(of line: Substring, after prefix: String) -> String? {
        guard line.hasPrefix(prefix) else { return nil }
        return line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
    }
}
