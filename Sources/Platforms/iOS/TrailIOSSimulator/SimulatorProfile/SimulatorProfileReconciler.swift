import Foundation
import TrailRuntime

/// Checks what Trail asked for against what the guest did, and finishes the job where it can.
///
/// Two things go wrong on their own. The first-boot setup rewrites some override entries back to
/// enabled, so a label Trail disabled can come up anyway. And a job can stay alive after being
/// disabled, because disabling only keeps it from being loaded again. The first is reported; the
/// second is chased with a bounded number of `bootout` calls and then reported too.
///
/// A device that does not match what was asked is `ineffective`, with the list. It is never
/// reported slim.
public struct SimulatorProfileReconciler: Sendable {
    public static let defaultBootoutAttempts = 2
    /// How long a job gets to exit before it is read again, per attempt. A job just booted out is
    /// still listed while it shuts down (chronod takes about a second), and reading it at once
    /// called a job that was leaving one that disobeyed (seen on a real Mac).
    public static let defaultSettleNanoseconds: [UInt64] = [500_000_000, 1_500_000_000]

    private let control: SimulatorLaunchdControl
    private let bootoutAttempts: Int
    private let settleNanoseconds: [UInt64]

    public init(
        control: SimulatorLaunchdControl,
        bootoutAttempts: Int = defaultBootoutAttempts,
        settleNanoseconds: [UInt64] = defaultSettleNanoseconds
    ) {
        self.control = control
        self.bootoutAttempts = max(0, bootoutAttempts)
        self.settleNanoseconds = settleNanoseconds
    }

    public func reconcile(
        desiredDisabled: Set<String>,
        phase: SimulatorProfilePhase,
        missingInRuntime: [String] = [],
        catalogVersion: Int,
        runtimeBuild: String
    ) async -> SimulatorProfileState {
        guard !desiredDisabled.isEmpty else {
            return SimulatorProfileState(
                condition: .stock,
                missingInRuntime: missingInRuntime,
                catalogVersion: catalogVersion,
                runtimeBuild: runtimeBuild
            )
        }

        var running: Set<String>
        let storeView: Set<String>
        do {
            // Two crossings; the guest answers both of them independently.
            async let disabled = control.disabledLabels()
            async let listed = control.runningLabels()
            (storeView, running) = try await (disabled, listed)
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Could not read the guest's launchd view for \(control.udid, privacy: .id); reporting the profile as ineffective. cause=\(error: error)"
            )
            return SimulatorProfileState(
                condition: .ineffective,
                phase: phase,
                desiredDisabled: desiredDisabled.sorted(),
                missingInRuntime: missingInRuntime,
                catalogVersion: catalogVersion,
                runtimeBuild: runtimeBuild
            )
        }

        // In a live slim nothing was written, so the store says nothing about these labels; the
        // only proof there is the absence of a process.
        let lost = phase == .boot ? desiredDisabled.subtracting(storeView) : []

        var stillRunning = desiredDisabled.intersection(running)
        var attempt = 0
        while !stillRunning.isEmpty, attempt < bootoutAttempts {
            attempt += 1
            let outcome = await control.bootout(labels: stillRunning.sorted())
            IOSSimulatorLog.runtime.debug(
                "Chased \(stillRunning.count, privacy: .public) disabled-but-alive jobs on \(control.udid, privacy: .id) attempt=\(attempt, privacy: .public) booted-out=\(outcome.succeeded.count, privacy: .public)"
            )
            let settle = settleNanoseconds.isEmpty
                ? 0
                : settleNanoseconds[min(attempt - 1, settleNanoseconds.count - 1)]
            if settle > 0 {
                do {
                    try await Task.sleep(nanoseconds: settle)
                } catch {
                    IOSSimulatorLog.runtime.debug("Reconcile settle cancelled for \(control.udid, privacy: .id)")
                    break
                }
            }
            guard let refreshed = try? await control.runningLabels() else { break }
            running = refreshed
            stillRunning = desiredDisabled.intersection(running)
        }

        let effective = desiredDisabled.subtracting(lost).subtracting(stillRunning)
        let honored = lost.isEmpty && stillRunning.isEmpty
        return SimulatorProfileState(
            condition: honored ? .slim : .ineffective,
            phase: phase,
            desiredDisabled: desiredDisabled.sorted(),
            effectiveDisabled: effective.sorted(),
            lost: lost.sorted(),
            runningButDisabled: stillRunning.sorted(),
            missingInRuntime: missingInRuntime,
            catalogVersion: catalogVersion,
            runtimeBuild: runtimeBuild
        )
    }
}
