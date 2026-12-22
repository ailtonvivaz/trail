import Foundation
import Observation
import TrailClient
import TrailLogging

/// Settings › Platforms › Trail Microphone. It follows the `microphoneDriver` topic (a snapshot on
/// subscribe, then every change, whoever made it) and sends the changes the person confirms.
@MainActor
@Observable
final class MicrophoneDriverController {
    enum Work: Equatable {
        /// `restartingSimulators`: the same request also restarts the simulators that lose sound.
        case change(MicrophoneDriverChange, restartingSimulators: Bool)
        case restartingSimulators
    }

    /// The driver as last observed; nil until the first value.
    private(set) var state: MicrophoneDriverState?
    /// What is running now, if anything.
    private(set) var work: Work?
    /// The change waiting for the person's confirmation.
    var pendingChange: MicrophoneDriverChange?
    /// Keep the names and IDs together while the live observation continues to change.
    private var confirmationSimulators: [MicrophoneDriverState.Simulator] = []
    /// The last action's error. Cleared by the next action.
    private(set) var presentedError: PresentationError?

    private let service: (any DesktopMicrophoneServicing)?
    private let restartSimulator: @Sendable (String) async throws -> Void
    private var followTask: Task<Void, Never>?

    init(
        service: (any DesktopMicrophoneServicing)?,
        restartSimulator: @escaping @Sendable (String) async throws -> Void = { _ in }
    ) {
        self.service = service
        self.restartSimulator = restartSimulator
    }

    // MARK: Derived

    var isWorking: Bool { work != nil }

    var openSimulatorNames: [String] { confirmationSimulators.map(\.name) }

    var simulatorsWithoutSound: [MicrophoneDriverState.Simulator] { state?.simulatorsWithoutSound ?? [] }

    /// The change the row's button asks to confirm: nil while the status is unknown.
    var offeredChange: MicrophoneDriverChange? {
        switch state?.status {
        case .missing: .install
        case .outdated: .update
        case .installed, .notLoaded: .remove
        case nil: nil
        }
    }

    // MARK: Lifecycle

    /// Follows the topic until cancelled (the pane went away).
    func follow() async {
        guard let service else { return }
        let stream = await service.microphoneDriverChanges()
        do {
            for try await observed in stream {
                switch observed {
                case let .value(driver): state = driver
                case let .stale(error):
                    DesktopLog.application.debug("Microphone driver follow is reconnecting code=\(error: error)")
                case .gap:
                    DesktopLog.application.debug("Microphone driver follow gap")
                case .current:
                    break
                }
            }
        } catch is CancellationError {
            DesktopLog.application.debug("Microphone driver follow cancelled")
        } catch {
            DesktopLog.application.error("Microphone driver follow ended code=\(error: error)")
        }
    }

    // MARK: Actions

    func confirmChange() {
        presentedError = nil
        confirmationSimulators = state?.openSimulators ?? []
        pendingChange = offeredChange
    }

    /// The change that installs the driver, with the simulators open now; nil when there is nothing to install.
    func prepareInstall() -> MicrophoneDriverChange? {
        guard let state, state.status == .missing || state.status == .outdated else { return nil }
        presentedError = nil
        confirmationSimulators = state.openSimulators
        return .installing(over: state.status)
    }

    /// The same, reading the driver first: nothing follows it while Settings is closed.
    func readInstall() async throws -> MicrophoneDriverChange? {
        guard let service else { return nil }
        state = try await service.microphoneDriver()
        return prepareInstall()
    }

    func perform(
        _ change: MicrophoneDriverChange, restartSimulators: Bool,
        onFailure: (@MainActor (PresentationError) -> Void)? = nil
    ) {
        guard let service, work == nil else { return }
        presentedError = nil
        let confirmedIDs = confirmationSimulators.map(\.deviceID)
        work = .change(change, restartingSimulators: restartSimulators)
        Task { [weak self] in
            do {
                let driver = try await service.changeMicrophoneDriver(
                    change.action, restartSimulators: restartSimulators, confirmedSimulatorIDs: confirmedIDs
                )
                self?.state = driver
            } catch is CancellationError {
                DesktopLog.application.debug("Microphone driver change cancelled change=\(change.logName, privacy: .public)")
            } catch {
                let presented = PresentationError.map(error)
                if presented.reason == "authorization_cancelled" {
                    // The person dismissed the administrator prompt: nothing to report.
                    DesktopLog.application.debug(
                        "Microphone driver change not authorized change=\(change.logName, privacy: .public)"
                    )
                } else {
                    DesktopLog.application.error(
                        "Microphone driver change failed change=\(change.logName, privacy: .public) code=\(error: error)"
                    )
                    self?.presentedError = presented
                    onFailure?(presented)
                }
            }
            self?.work = nil
        }
    }

    /// Restarts every simulator that lost sound; the topic reports the rest.
    func restartSimulatorsWithoutSound() {
        guard work == nil else { return }
        let simulators = simulatorsWithoutSound
        guard !simulators.isEmpty else { return }
        presentedError = nil
        work = .restartingSimulators
        let restart = restartSimulator
        Task { [weak self] in
            for simulator in simulators {
                do {
                    try await restart(simulator.deviceID)
                } catch is CancellationError {
                    DesktopLog.application.debug("Simulator restart cancelled device=\(simulator.deviceID, privacy: .id)")
                    break
                } catch {
                    DesktopLog.application.error(
                        "Simulator restart failed device=\(simulator.deviceID, privacy: .id) code=\(error: error)"
                    )
                    self?.presentedError = PresentationError.map(error)
                }
            }
            self?.work = nil
        }
    }
}
