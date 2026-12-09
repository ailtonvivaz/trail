import Foundation
import TrailAndroidShared

package struct AndroidScrcpyLaunchConfiguration: Sendable, Hashable {
    package let adbPath: String
    package let serial: String
    package let serverArtifactURL: URL
    package let sessionID: UInt32
    package let maximumSize: Int

    /// The mirror's longer side, in pixels. scrcpy's `max_size` caps the longer side, so a
    /// 1080×2400 phone streams at 720×1600: sharp on a Retina window, inside the guest encoder's
    /// 2048 cap (the only encoder the emulator offers is software AVC), measured ~+14 ms per
    /// frame over 1080.
    package static let defaultMaximumSize = 1_600
    package let maximumFramesPerSecond: Int
    package let videoBitRate: Int
    package let role: Role

    /// What the scrcpy server of this launch is for. Each launch has its own `scid`, so its jar, socket and
    /// guest process never collide with another server on the same device.
    package enum Role: Sendable, Hashable {
        /// The mirror: H.264 video plus the control channel.
        case mirror
        /// Recording sound: raw PCM of the device's playback, no video and no control.
        case audioCapture
    }

    /// The same launch over another adb route of the device (same scid, so the same guest resources).
    package func replacingSerial(_ serial: String) throws -> AndroidScrcpyLaunchConfiguration {
        try AndroidScrcpyLaunchConfiguration(
            adbPath: adbPath,
            serial: serial,
            serverArtifactURL: serverArtifactURL,
            sessionID: sessionID,
            maximumSize: maximumSize,
            maximumFramesPerSecond: maximumFramesPerSecond,
            videoBitRate: videoBitRate,
            role: role
        )
    }

    package init(
        adbPath: String,
        serial: String,
        serverArtifactURL: URL,
        sessionID: UInt32,
        maximumSize: Int = AndroidScrcpyLaunchConfiguration.defaultMaximumSize,
        maximumFramesPerSecond: Int = 60,
        videoBitRate: Int = 8_000_000,
        role: Role = .mirror
    ) throws {
        guard !adbPath.isEmpty,
              !serial.isEmpty,
              serverArtifactURL.isFileURL,
              sessionID <= 0x7FFF_FFFF,
              maximumSize >= 0,
              maximumFramesPerSecond > 0,
              videoBitRate > 0
        else {
            throw AndroidScrcpyProcessError.invalidLaunch
        }
        self.adbPath = adbPath
        self.serial = serial
        self.serverArtifactURL = serverArtifactURL.standardizedFileURL
        self.sessionID = sessionID
        self.maximumSize = maximumSize
        self.maximumFramesPerSecond = maximumFramesPerSecond
        self.videoBitRate = videoBitRate
        self.role = role
    }

    package var sessionIDHex: String {
        String(format: "%08x", sessionID)
    }

    package var socketName: String { "scrcpy_\(sessionIDHex)" }
    package var remoteArtifactPath: String {
        "/data/local/tmp/trail-scrcpy-\(sessionIDHex).jar"
    }

    package var pushCommand: AndroidCommand {
        AndroidCommand(
            executable: adbPath,
            arguments: ["-s", serial, "push", serverArtifactURL.path, remoteArtifactPath]
        )
    }

    package var serverCommand: AndroidCommand {
        switch role {
        case .mirror: mirrorServerCommand
        case .audioCapture: audioCaptureServerCommand
        }
    }

    private var mirrorServerCommand: AndroidCommand {
        AndroidCommand(
            executable: adbPath,
            arguments: [
                "-s", serial, "shell",
                "CLASSPATH=\(remoteArtifactPath)",
                "app_process", "/", "com.genymobile.scrcpy.Server",
                AndroidScrcpyProtocol.serverVersion,
                "scid=\(sessionIDHex)",
                // The server listens on `localabstract:<socketName>` and Trail opens it through
                // the adb server's socket: no port on the host that another process could take.
                "tunnel_forward=true",
                "audio=false",
                "control=true",
                "cleanup=true",
                "video_codec=h264",
                "max_size=\(maximumSize)",
                "max_fps=\(maximumFramesPerSecond)",
                "video_bit_rate=\(videoBitRate)",
                "log_level=info",
            ],
            outputLimitBytes: 1 * 1_024 * 1_024
        )
    }

    /// Sound only: raw PCM of what the device plays. `audio_dup` (Android 13+) keeps the sound playing on the
    /// device while it is captured; the caller never launches this below API 33.
    private var audioCaptureServerCommand: AndroidCommand {
        AndroidCommand(
            executable: adbPath,
            arguments: [
                "-s", serial, "shell",
                "CLASSPATH=\(remoteArtifactPath)",
                "app_process", "/", "com.genymobile.scrcpy.Server",
                AndroidScrcpyProtocol.serverVersion,
                "scid=\(sessionIDHex)",
                "tunnel_forward=true",
                "video=false",
                "control=false",
                "audio=true",
                "audio_codec=raw",
                "audio_source=playback",
                "audio_dup=true",
                "cleanup=true",
                "log_level=info",
            ],
            outputLimitBytes: 1 * 1_024 * 1_024
        )
    }

    package var removeArtifactCommand: AndroidCommand {
        AndroidCommand(
            executable: adbPath,
            arguments: ["-s", serial, "shell", "rm", "-f", remoteArtifactPath]
        )
    }

    package var guestProcessProbeCommand: AndroidCommand {
        AndroidCommand(
            executable: adbPath,
            arguments: ["-s", serial, "shell", "ps", "-A", "-o", "PID,ARGS"],
            outputLimitBytes: 2 * 1_024 * 1_024
        )
    }

    package func guestProcessKillCommand(pid: Int32) -> AndroidCommand {
        AndroidCommand(
            executable: adbPath,
            arguments: ["-s", serial, "shell", "kill", "-2", String(pid)]
        )
    }

    package var remoteArtifactAbsenceProbeCommand: AndroidCommand {
        AndroidCommand(
            executable: adbPath,
            arguments: ["-s", serial, "shell", "test", "!", "-e", remoteArtifactPath]
        )
    }
}

package struct AndroidScrcpyCleanupIssue: Sendable, Hashable {
    package let operation: String
    package let cause: String
}

package struct AndroidScrcpyCleanupReport: Sendable, Hashable {
    package let processTerminated: Bool
    package let guestProcessAbsent: Bool
    package let remoteArtifactAbsent: Bool
    package let issues: [AndroidScrcpyCleanupIssue]

    package init(
        processTerminated: Bool,
        guestProcessAbsent: Bool,
        remoteArtifactAbsent: Bool = true,
        issues: [AndroidScrcpyCleanupIssue]
    ) {
        self.processTerminated = processTerminated
        self.guestProcessAbsent = guestProcessAbsent
        self.remoteArtifactAbsent = remoteArtifactAbsent
        self.issues = issues
    }

    package var resourceAbsenceProven: Bool {
        guestProcessAbsent && remoteArtifactAbsent
    }
    package var isClean: Bool { resourceAbsenceProven && issues.isEmpty }
}

package enum AndroidScrcpyProcessError: Error, Sendable, Hashable {
    case invalidLaunch
    case commandFailed(operation: String, standardError: String)
    case startRolledBack(operation: String, cleanupIssues: [AndroidScrcpyCleanupIssue])
}

/// Owns the remote jar and the long-running scrcpy process as one transaction.
/// A failed start rolls back every acquired resource; stop is concurrent-safe and idempotent.
package actor AndroidScrcpyProcessLease {
    private enum State {
        case running(any AndroidRunnerRunningProcess)
        case stopping(Task<AndroidScrcpyCleanupReport, Never>)
        case stopped(AndroidScrcpyCleanupReport)
        case recovering(
            previous: AndroidScrcpyCleanupReport,
            task: Task<AndroidScrcpyCleanupReport, Never>
        )
    }

    private static let commandTimeoutNanoseconds: UInt64 = 10_000_000_000

    private let configuration: AndroidScrcpyLaunchConfiguration
    private let commandExecutor: any AndroidCommandExecuting
    private var state: State

    private init(
        configuration: AndroidScrcpyLaunchConfiguration,
        commandExecutor: any AndroidCommandExecuting,
        process: any AndroidRunnerRunningProcess
    ) {
        self.configuration = configuration
        self.commandExecutor = commandExecutor
        state = .running(process)
    }

    package static func start(
        configuration: AndroidScrcpyLaunchConfiguration,
        commandExecutor: any AndroidCommandExecuting = AndroidSubprocessCommandExecutor(),
        processExecutor: any AndroidRunnerProcessExecuting = AndroidSubprocessRunnerProcessExecutor()
    ) async throws -> AndroidScrcpyProcessLease {
        var pushed = false
        do {
            try await requireSuccess(
                configuration.pushCommand,
                operation: "push",
                executor: commandExecutor
            )
            pushed = true
            let process = processExecutor.start(configuration.serverCommand)
            return AndroidScrcpyProcessLease(
                configuration: configuration,
                commandExecutor: commandExecutor,
                process: process
            )
        } catch {
            let issues = await cleanupCommands(
                configuration: configuration,
                commandExecutor: commandExecutor,
                removeArtifact: pushed
            )
            throw AndroidScrcpyProcessError.startRolledBack(
                operation: String(describing: error),
                cleanupIssues: issues
            )
        }
    }

    package func waitForExit() async throws -> AndroidCommandResult {
        switch state {
        case let .running(process): return try await process.wait()
        case let .stopping(task):
            _ = await task.value
            throw CancellationError()
        case .recovering:
            throw CancellationError()
        case .stopped:
            throw CancellationError()
        }
    }

    package func stop() async -> AndroidScrcpyCleanupReport {
        switch state {
        case let .stopped(report): return report
        case let .stopping(task):
            let report = await task.value
            state = .stopped(report)
            return report
        case let .recovering(previous, _):
            return previous
        case let .running(process):
            let configuration = configuration
            let commandExecutor = commandExecutor
            let task = Task {
                let terminated = await process.terminate() != nil
                let guestCleanup = await Self.stopGuestAndProveAbsence(
                    configuration: configuration,
                    commandExecutor: commandExecutor
                )
                let resourceIssues = await Self.cleanupCommands(
                    configuration: configuration,
                    commandExecutor: commandExecutor,
                    removeArtifact: true
                )
                return AndroidScrcpyCleanupReport(
                    processTerminated: terminated,
                    guestProcessAbsent: guestCleanup.absent,
                    remoteArtifactAbsent: !resourceIssues.contains {
                        $0.operation == "remove_artifact"
                    },
                    issues: guestCleanup.issues + resourceIssues
                )
            }
            state = .stopping(task)
            let report = await task.value
            state = .stopped(report)
            return report
        }
    }

    /// Re-audits and recovers only resources owned by this scrcpy `scid`. An inconclusive result
    /// remains retryable; a fully proven result is cached and reused without touching ADB again.
    /// `guestSerial` runs the guest proofs and artifact removal over another route of the same
    /// device when the launch serial is gone (the cable was pulled, the same boot is on Wi-Fi).
    package func recoverAbsence(guestSerial: String? = nil) async -> AndroidScrcpyCleanupReport {
        switch state {
        case .running, .stopping:
            _ = await stop()
            return await recoverAbsence(guestSerial: guestSerial)
        case let .recovering(_, task):
            let report = await task.value
            state = .stopped(report)
            return report
        case let .stopped(report):
            guard !report.resourceAbsenceProven else { return report }
            let configuration = recoveryConfiguration(guestSerial: guestSerial)
            let commandExecutor = commandExecutor
            let task = Task {
                await Self.recoverOwnedResources(
                    previous: report,
                    configuration: configuration,
                    commandExecutor: commandExecutor
                )
            }
            state = .recovering(previous: report, task: task)
            let recovered = await task.value
            state = .stopped(recovered)
            return recovered
        }
    }

    private func recoveryConfiguration(guestSerial: String?) -> AndroidScrcpyLaunchConfiguration {
        guard let guestSerial, guestSerial != configuration.serial else { return configuration }
        do {
            return try configuration.replacingSerial(guestSerial)
        } catch {
            AndroidLog.stream.debug(
                "scrcpy recovery kept the launch serial: override rejected causeType=\(String(reflecting: type(of: error)), privacy: .private)"
            )
            return configuration
        }
    }

    private static func requireSuccess(
        _ command: AndroidCommand,
        operation: String,
        executor: any AndroidCommandExecuting
    ) async throws {
        let result = try await executor.run(
            command,
            timeoutNanoseconds: commandTimeoutNanoseconds
        )
        guard result.termination.succeeded else {
            throw AndroidScrcpyProcessError.commandFailed(
                operation: operation,
                standardError: result.standardError
            )
        }
    }

    private static func cleanupCommands(
        configuration: AndroidScrcpyLaunchConfiguration,
        commandExecutor: any AndroidCommandExecuting,
        removeArtifact: Bool
    ) async -> [AndroidScrcpyCleanupIssue] {
        var issues: [AndroidScrcpyCleanupIssue] = []
        if removeArtifact {
            await cleanup(
                configuration.removeArtifactCommand,
                operation: "remove_artifact",
                executor: commandExecutor,
                issues: &issues
            )
        }
        return issues
    }

    private static func stopGuestAndProveAbsence(
        configuration: AndroidScrcpyLaunchConfiguration,
        commandExecutor: any AndroidCommandExecuting
    ) async -> (absent: Bool, issues: [AndroidScrcpyCleanupIssue]) {
        var issues: [AndroidScrcpyCleanupIssue] = []
        let initial = await guestProcessIDs(
            configuration: configuration,
            commandExecutor: commandExecutor
        )
        guard let initialPIDs = initial.pids else {
            if let issue = initial.issue { issues.append(issue) }
            return (false, issues)
        }
        guard !initialPIDs.isEmpty else { return (true, issues) }

        for pid in initialPIDs {
            await cleanup(
                configuration.guestProcessKillCommand(pid: pid),
                operation: "kill_guest_\(pid)",
                executor: commandExecutor,
                issues: &issues
            )
        }

        do {
            try await Task.sleep(nanoseconds: 50_000_000)
        } catch {
            issues.append(
                .init(operation: "await_guest_exit", cause: String(describing: error))
            )
        }

        let final = await guestProcessIDs(
            configuration: configuration,
            commandExecutor: commandExecutor
        )
        guard let finalPIDs = final.pids else {
            if let issue = final.issue { issues.append(issue) }
            return (false, issues)
        }
        guard finalPIDs.isEmpty else {
            issues.append(
                .init(
                    operation: "prove_guest_absence",
                    cause: "The scoped scrcpy guest process remained live after teardown."
                )
            )
            return (false, issues)
        }
        return (true, issues)
    }

    private static func recoverOwnedResources(
        previous: AndroidScrcpyCleanupReport,
        configuration: AndroidScrcpyLaunchConfiguration,
        commandExecutor: any AndroidCommandExecuting
    ) async -> AndroidScrcpyCleanupReport {
        let guest = await stopGuestAndProveAbsence(
            configuration: configuration,
            commandExecutor: commandExecutor
        )

        await attemptRecoveryCleanup(
            configuration.removeArtifactCommand,
            operation: "remove_artifact",
            executor: commandExecutor
        )

        let artifact = await proveRemoteArtifactAbsent(
            configuration: configuration,
            commandExecutor: commandExecutor
        )
        let proofIssues = guest.issues + [artifact.issue].compactMap { $0 }
        return AndroidScrcpyCleanupReport(
            processTerminated: previous.processTerminated,
            guestProcessAbsent: guest.absent,
            remoteArtifactAbsent: artifact.absent,
            issues: proofIssues
        )
    }

    private static func attemptRecoveryCleanup(
        _ command: AndroidCommand,
        operation: String,
        executor: any AndroidCommandExecuting
    ) async {
        do {
            let result = try await executor.run(
                command,
                timeoutNanoseconds: commandTimeoutNanoseconds
            )
            if !result.termination.succeeded {
                AndroidLog.stream.debug("scrcpy recovery command was inconclusive operation=\(operation, privacy: .private)")
            }
        } catch {
            AndroidLog.stream.debug(
                "scrcpy recovery command failed operation=\(operation, privacy: .private) causeType=\(String(reflecting: type(of: error)), privacy: .private)"
            )
        }
    }

    private static func proveRemoteArtifactAbsent(
        configuration: AndroidScrcpyLaunchConfiguration,
        commandExecutor: any AndroidCommandExecuting
    ) async -> (absent: Bool, issue: AndroidScrcpyCleanupIssue?) {
        do {
            let result = try await commandExecutor.run(
                configuration.remoteArtifactAbsenceProbeCommand,
                timeoutNanoseconds: commandTimeoutNanoseconds
            )
            guard result.termination.succeeded else {
                return (
                    false,
                    .init(operation: "probe_artifact", cause: result.standardError)
                )
            }
            return (true, nil)
        } catch {
            return (
                false,
                .init(operation: "probe_artifact", cause: String(describing: error))
            )
        }
    }

    private static func guestProcessIDs(
        configuration: AndroidScrcpyLaunchConfiguration,
        commandExecutor: any AndroidCommandExecuting
    ) async -> (pids: [Int32]?, issue: AndroidScrcpyCleanupIssue?) {
        do {
            let result = try await commandExecutor.run(
                configuration.guestProcessProbeCommand,
                timeoutNanoseconds: commandTimeoutNanoseconds
            )
            guard result.termination.succeeded else {
                return (
                    nil,
                    .init(operation: "probe_guest", cause: result.standardError)
                )
            }
            let sessionArgument = "scid=\(configuration.sessionIDHex)"
            var pids: [Int32] = []
            for line in result.standardOutput.split(whereSeparator: \.isNewline) {
                let fields = line.split(whereSeparator: \.isWhitespace)
                guard fields.contains(where: { $0 == "com.genymobile.scrcpy.Server" }),
                      fields.contains(where: { $0 == Substring(sessionArgument) }),
                      let pidField = fields.first,
                      let pid = Int32(pidField)
                else { continue }
                pids.append(pid)
            }
            return (Array(Set(pids)).sorted(), nil)
        } catch {
            return (
                nil,
                .init(operation: "probe_guest", cause: String(describing: error))
            )
        }
    }

    private static func cleanup(
        _ command: AndroidCommand,
        operation: String,
        executor: any AndroidCommandExecuting,
        issues: inout [AndroidScrcpyCleanupIssue]
    ) async {
        do {
            let result = try await executor.run(
                command,
                timeoutNanoseconds: commandTimeoutNanoseconds
            )
            if !result.termination.succeeded {
                issues.append(.init(operation: operation, cause: result.standardError))
            }
        } catch {
            issues.append(.init(operation: operation, cause: String(describing: error)))
        }
    }
}
