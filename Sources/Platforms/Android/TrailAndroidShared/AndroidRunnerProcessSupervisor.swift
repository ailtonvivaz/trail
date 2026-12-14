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

    /// Says how the Runner's instrumentation ended. The Runner reports why it closed only in the result
    /// `am instrument -w` prints, so a generation that ends on its own would otherwise leave no trace.
    private static func logOutcome(of process: any AndroidRunnerRunningProcess, serial: String) async {
        do {
            let result = try await process.wait()
            let outcome = AndroidRunnerInstrumentationOutcome(output: result.standardOutput)
            AndroidLog.runner.debug(
                "android_runner_instrumentation_ended serial=\(serial, privacy: .private) termination=\(String(describing: result.termination), privacy: .private) code=\(outcome.code ?? "none", privacy: .private) closed=\(outcome.closed ?? "none", privacy: .private) errorType=\(outcome.errorType ?? "none", privacy: .private) message=\(outcome.message ?? "none", privacy: .private)"
            )
        } catch {
            AndroidLog.runner.debug(
                "android_runner_instrumentation_outcome_unreadable serial=\(serial, privacy: .private) error=\(error: error)"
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

/// The result `am instrument -w` prints when the Runner's instrumentation finishes: its result code and
/// the keys the Runner puts in its result bundle (`closed`, and on failure `errorType` and `message`).
package struct AndroidRunnerInstrumentationOutcome: Sendable, Equatable {
    package let code: String?
    package let closed: String?
    package let errorType: String?
    package let message: String?

    package init(code: String?, closed: String?, errorType: String?, message: String?) {
        self.code = code
        self.closed = closed
        self.errorType = errorType
        self.message = message
    }

    package init(output: String) {
        var results: [String: String] = [:]
        var code: String?
        for line in output.split(whereSeparator: \.isNewline) {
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
            message: results["message"]
        )
    }

    private static func value(of line: Substring, after prefix: String) -> String? {
        guard line.hasPrefix(prefix) else { return nil }
        return line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
    }
}
