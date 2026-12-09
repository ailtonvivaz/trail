import OSLog
import TrailClient

protocol DesktopRuntimeOperabilityServicing: Sendable {
    func daemonStatus() async -> DaemonPresentationState
    func daemonHealth() async throws -> DesktopDaemonHealth?
    /// The host readiness (what the Doctor reports): the current value, then every change, whoever
    /// caused it. No pull and no re-probe from the Desktop.
    func observeHostReadiness() async -> AsyncThrowingStream<DesktopObserved<DesktopHostReadiness>, any Error>
    func deviceCatalog() async throws -> DesktopDeviceCatalog
    func runtimeActivities() async throws -> [DesktopRuntimeActivity]
    /// The daemon's Runtime Session registry as activities: the current value, then every change.
    /// The client below reconnects and resubscribes on its own; the stream never needs reopening.
    func observeRuntimeActivities() async -> AsyncThrowingStream<DesktopObserved<[DesktopRuntimeActivity]>, any Error>
    /// The device catalog: the current value, then every device that appears, leaves or changes
    /// state, whoever changed it. Crashes are their own flow (`observeCrashes`).
    func observeDeviceCatalog() async -> AsyncThrowingStream<DesktopObserved<DesktopDeviceCatalog>, any Error>
    func runtimeToolCapabilities(deviceID: String) async throws -> [DesktopRuntimeToolCapability]
}

extension DesktopRuntimeOperabilityServicing {
    /// Finite compatibility bootstrap for services without the observation channel: one value,
    /// then the end. Never add a timer here because `runtimeActivities()` is an ensuring REST
    /// request.
    func observeRuntimeActivities() async -> AsyncThrowingStream<DesktopObserved<[DesktopRuntimeActivity]>, any Error> {
        let service = self
        return AsyncThrowingStream { continuation in
            let read = Task {
                do {
                    continuation.yield(.value(try await service.runtimeActivities()))
                    continuation.finish()
                } catch {
                    DesktopLog.runtime.debug(
                        "Finite runtime activity read failed code=\(error: error)"
                    )
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in read.cancel() }
        }
    }

    /// Services without the observation channel only have the listings they were asked for.
    func observeDeviceCatalog() async -> AsyncThrowingStream<DesktopObserved<DesktopDeviceCatalog>, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

/// One element of a Desktop observation: the daemon's live state, already mapped to Desktop models.
///
/// The shared connection under `TrailClient.observe` reconnects and resubscribes by itself, so a
/// consumer only reacts to these elements; it never reopens, retries or backs off.
enum DesktopObserved<Value: Sendable>: Sendable {
    /// State: the current value and every change. Flow: one event, in order.
    case value(Value)
    /// Flow only: events were lost (dropped for a slow reader, or a history gap the daemon could
    /// not replay). Whoever depends on them reloads.
    case gap
    /// The connection to the daemon was lost and is being re-established; the last value may be
    /// old.
    case stale(PresentationError)
    /// Reconnected and nothing changed: the last value stands.
    case current
}
