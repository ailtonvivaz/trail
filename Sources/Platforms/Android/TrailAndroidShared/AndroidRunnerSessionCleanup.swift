import Foundation
import TrailRuntime

/// Idempotent reverse-order cleanup for one Android Runner generation.
package actor AndroidRunnerSessionCleanup {
    private let adbPath: String
    private let serial: String
    private let token: GenerationToken
    private let processSupervisor: AndroidRunnerProcessSupervisor
    private let state: AndroidRunnerGenerationState
    private let timeoutNanoseconds: UInt64

    private var connection: (any AndroidRunnerRecoverableConnection)?
    private var streamHub: (any AndroidScreenStreamHubbing)?
    private var unlockWatcher: Task<Void, Never>?
    /// A host-side resource of the generation the screen stream rides on (the Emulator's gRPC
    /// connection); closed after the stream, before the Runner.
    private var hostResourceClose: (@Sendable () async -> Void)?
    private var cleanupTask: Task<SessionTeardownReport, Never>?

    package init(
        adbPath: String,
        serial: String,
        token: GenerationToken,
        processSupervisor: AndroidRunnerProcessSupervisor,
        state: AndroidRunnerGenerationState,
        timeoutNanoseconds: UInt64,
    ) {
        self.adbPath = adbPath
        self.serial = serial
        self.token = token
        self.processSupervisor = processSupervisor
        self.state = state
        self.timeoutNanoseconds = timeoutNanoseconds
    }

    package func attachConnection(_ connection: any AndroidRunnerRecoverableConnection) -> Bool {
        guard cleanupTask == nil, self.connection == nil else { return false }
        self.connection = connection
        return true
    }

    package func attachStreamHub(_ streamHub: any AndroidScreenStreamHubbing) -> Bool {
        guard cleanupTask == nil, self.streamHub == nil else { return false }
        self.streamHub = streamHub
        return true
    }

    /// A host-side resource the generation's screen stream rides on (the Emulator's gRPC
    /// connection). Cleanup closes it after the stream has shut down.
    package func attachHostResource(close: @escaping @Sendable () async -> Void) -> Bool {
        guard cleanupTask == nil, hostResourceClose == nil else { return false }
        hostResourceClose = close
        return true
    }

    /// The task that waits for a locked device to be unlocked and then starts the Runner.
    /// Cleanup cancels and awaits it first, so a Runner it starts is either attached here (and
    /// shut down) or retired by the absence proof that follows.
    package func attachUnlockWatcher(_ watcher: Task<Void, Never>) -> Bool {
        guard cleanupTask == nil, unlockWatcher == nil else { return false }
        unlockWatcher = watcher
        return true
    }

    /// Ends the generation's Runner before the device reboots inside the Session (the reboot
    /// would end it anyway): cancels the unlock watcher, shuts the Runner down and proves its
    /// process absent. The stream hub and the Emulator connection stay; afterwards a new Runner
    /// and unlock watcher can be attached.
    package func releaseRunner() async -> SessionTeardownReport {
        guard cleanupTask == nil else {
            return SessionTeardownReport(
                resourceAbsenceProven: false,
                failures: [CleanupFailure(
                    resource: "android-runner-process",
                    code: .runnerUnavailable,
                    message: "The Android Session is shutting down."
                )]
            )
        }
        if let unlockWatcher {
            unlockWatcher.cancel()
            await unlockWatcher.value
            self.unlockWatcher = nil
        }
        let released = connection
        connection = nil
        let connectionReport = if let released {
            await released.shutdown()
        } else {
            SessionTeardownReport(resourceAbsenceProven: true)
        }
        let processReport = await stopProcessAndProveAbsence()
        return SessionTeardownReport(
            resourceAbsenceProven: connectionReport.resourceAbsenceProven
                && processReport.resourceAbsenceProven,
            failures: connectionReport.failures + processReport.failures
        )
    }

    package func run() async -> SessionTeardownReport {
        if let cleanupTask {
            return await cleanupTask.value
        }

        let unlockWatcher = unlockWatcher
        let streamHub = streamHub
        let hostResourceClose = hostResourceClose
        let adbPath = adbPath
        let serial = serial
        let token = token
        let processSupervisor = processSupervisor
        let state = state
        let timeoutNanoseconds = timeoutNanoseconds
        let task = Task<SessionTeardownReport, Never> { [self] in
            if let unlockWatcher {
                unlockWatcher.cancel()
                await unlockWatcher.value
            }
            // Read after the watcher settled: a Runner it attached is shut down here.
            let connection = self.connection
            let streamReport = if let streamHub {
                await streamHub.shutdown()
            } else {
                SessionTeardownReport(resourceAbsenceProven: true)
            }
            // Host-side only (an HTTP/2 connection to the Emulator): nothing in the guest to prove.
            await hostResourceClose?()
            let connectionReport = if let connection {
                await connection.shutdown()
            } else {
                SessionTeardownReport(resourceAbsenceProven: true)
            }

            let processReport: SessionTeardownReport
            do {
                let absence = try await processSupervisor.stopAndProveAbsence(
                    adbPath: adbPath,
                    serial: serial,
                    timeoutNanoseconds: timeoutNanoseconds,
                )
                var failures: [CleanupFailure] = []
                if !absence.guestProcessAbsent {
                    failures.append(
                        CleanupFailure(
                            resource: "android-runner-guest-process",
                            code: .runnerUnavailable,
                            message: "The Android Runner guest process could not be stopped.",
                        ),
                    )
                }
                processReport = SessionTeardownReport(
                    resourceAbsenceProven: absence.resourceAbsenceProven,
                    failures: failures,
                )
            } catch let error as AndroidRunnerProcessError {
                processReport = SessionTeardownReport(
                    resourceAbsenceProven: false,
                    failures: [
                        CleanupFailure(
                            resource: "android-runner-process",
                            code: .hostTransportUnavailable,
                            message: error.diagnostic.message,
                        ),
                    ],
                )
            } catch {
                processReport = SessionTeardownReport(
                    resourceAbsenceProven: false,
                    failures: [
                        CleanupFailure(
                            resource: "android-runner-process",
                            code: .internal,
                            message: "The Android Runner process cleanup failed.",
                        ),
                    ],
                )
            }

            let report = SessionTeardownReport(
                resourceAbsenceProven: streamReport.resourceAbsenceProven
                    && connectionReport.resourceAbsenceProven
                    && processReport.resourceAbsenceProven,
                failures: streamReport.failures
                    + connectionReport.failures
                    + processReport.failures,
            )
            if report.resourceAbsenceProven {
                await state.release(token)
            } else {
                await state.markTeardownUnproven(token)
            }
            return report
        }
        cleanupTask = task
        return await task.value
    }

    /// `guestSerial` carries the adb guest commands over another route of the same-boot device
    /// when the generation's own serial is gone; the host-side process stays keyed by `serial`.
    package func recover(guestSerial: String? = nil) async -> SessionTeardownReport {
        if let unlockWatcher {
            unlockWatcher.cancel()
            await unlockWatcher.value
        }
        let streamReport = if let streamHub {
            await streamHub.recoverAbsence(guestSerial: guestSerial)
        } else {
            SessionTeardownReport(resourceAbsenceProven: true)
        }
        let connectionReport = if let connection {
            await connection.recoverAbsence()
        } else {
            SessionTeardownReport(resourceAbsenceProven: true)
        }
        let processReport = await stopProcessAndProveAbsence(guestSerial: guestSerial)
        let report = SessionTeardownReport(
            resourceAbsenceProven: streamReport.resourceAbsenceProven
                && connectionReport.resourceAbsenceProven
                && processReport.resourceAbsenceProven,
            failures: streamReport.failures
                + connectionReport.failures
                + processReport.failures,
        )
        if report.resourceAbsenceProven {
            await state.release(token)
        } else {
            await state.markTeardownUnproven(token)
        }
        return report
    }

    private func stopProcessAndProveAbsence(guestSerial: String? = nil) async -> SessionTeardownReport {
        do {
            let absence = try await processSupervisor.stopAndProveAbsence(
                adbPath: adbPath,
                serial: serial,
                guestSerial: guestSerial,
                timeoutNanoseconds: timeoutNanoseconds,
            )
            var failures: [CleanupFailure] = []
            if !absence.guestProcessAbsent {
                failures.append(
                    CleanupFailure(
                        resource: "android-runner-guest-process",
                        code: .runnerUnavailable,
                        message: "The Android Runner guest process could not be stopped.",
                    ),
                )
            }
            return SessionTeardownReport(
                resourceAbsenceProven: absence.resourceAbsenceProven,
                failures: failures,
            )
        } catch let error as AndroidRunnerProcessError {
            return SessionTeardownReport(
                resourceAbsenceProven: false,
                failures: [
                    CleanupFailure(
                        resource: "android-runner-process",
                        code: .hostTransportUnavailable,
                        message: error.diagnostic.message,
                    ),
                ],
            )
        } catch {
            return SessionTeardownReport(
                resourceAbsenceProven: false,
                failures: [
                    CleanupFailure(
                        resource: "android-runner-process",
                        code: .internal,
                        message: "The Android Runner process cleanup failed.",
                    ),
                ],
            )
        }
    }
}
