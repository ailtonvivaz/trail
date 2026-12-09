import Foundation
import Synchronization
import TrailRuntime

/// What the recovery reads and resets: the wireless pairing's Local Network evidence.
protocol AndroidLocalNetworkEvidenceSource: Sendable {
    func localNetworkEvidence() async -> AndroidLocalNetworkEvidence
    func changes() async -> AsyncStream<Void>
    func resetLocalNetworkEvidence() async
}

extension AndroidWirelessPairing: AndroidLocalNetworkEvidenceSource {}

/// The adapter's answer to a Local Network denial: when the evidence
/// turns `denied` and the adb server was left by a Trail daemon that has quit, restart it by itself;
/// every other server waits for the person's consent (`restartNow`). One restart at a time: the loop
/// handles one change before it reads the next.
final class AndroidLocalNetworkRecovery: Sendable {
    private static let logger = TrailLogger(.android, "device.adb-server")

    private let steward: AndroidADBServerSteward
    private let evidence: any AndroidLocalNetworkEvidenceSource
    private let task = Mutex<Task<Void, Never>?>(nil)
    private let intentTask = Mutex<Task<Void, Never>?>(nil)
    private let localNetwork: LocalNetworkIntent

    init(
        steward: AndroidADBServerSteward,
        evidence: any AndroidLocalNetworkEvidenceSource,
        localNetwork: LocalNetworkIntent = LocalNetworkIntent(isGranted: true)
    ) {
        self.steward = steward
        self.evidence = evidence
        self.localNetwork = localNetwork
    }

    /// Starts listening to evidence changes; a second call does nothing.
    func start() {
        startIntentWatch()
        task.withLock { current in
            guard current == nil else { return }
            current = Task { [self] in
                for await _ in await evidence.changes() {
                    if Task.isCancelled { break }
                    await evaluate()
                }
            }
        }
    }

    func stop() {
        task.withLock {
            $0?.cancel()
            $0 = nil
        }
        intentTask.withLock {
            $0?.cancel()
            $0 = nil
        }
    }

    /// Trail's adb servers start without mDNS until the user's Wi-Fi gesture: on it, restart the one Trail
    /// started so it browses (a server another program started keeps its own setting). Already granted at
    /// startup (a past gesture): the server Trail starts from now on has mDNS, nothing to restart.
    private func startIntentWatch() {
        intentTask.withLock { current in
            guard current == nil, !localNetwork.isGranted else { return }
            current = Task { [self] in
                guard await localNetwork.waitUntilGranted() != nil else { return }
                guard await steward.restartForLocalNetworkIntent() else { return }
                await evidence.resetLocalNetworkEvidence()
                Self.logger.notice("adb server restarted with mDNS after the user's Wi-Fi gesture")
            }
        }
    }

    /// Returns once the restart the user's Wi-Fi gesture triggered (if any) is over: the gesture's own
    /// `adb pair`/`connect` must not race the server kill, and QR pairing needs the new server's mDNS.
    func settled() async {
        startIntentWatch()
        let pending = intentTask.withLock { $0 }
        await pending?.value
    }

    /// One look at the evidence: restarts only a server a quit Trail left.
    func evaluate() async {
        guard case .denied = await evidence.localNetworkEvidence() else { return }
        guard await steward.restartIfLeftByTrail() else { return }
        await evidence.resetLocalNetworkEvidence()
        Self.logger.notice("adb server left by a quit Trail restarted after a Local Network denial")
    }

    /// Whether a restart from Trail would help: a denial, and a server this Trail did not start.
    func isRestartOffered() async -> Bool {
        guard case .denied = await evidence.localNetworkEvidence() else { return false }
        return await steward.starter() != .thisTrail
    }

    /// The restart the person agreed to: the old server's denial says nothing about the new one.
    func restartNow() async throws {
        try await steward.restart()
        await evidence.resetLocalNetworkEvidence()
    }
}
