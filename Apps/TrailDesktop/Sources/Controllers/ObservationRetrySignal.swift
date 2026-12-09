import Foundation
import TrailLogging

/// A one-shot read (a capability read before following a topic) that failed must not wait for a
/// button: it is tried again by itself when the feature's topic next says something changed
/// (no reload in the Desktop).
enum ObservationRetrySignal {
    /// Returns true when it is worth reading again: a change arrived after the topic's snapshot,
    /// or the daemon connection came back (`.stale`, then a reading). The snapshot sent on
    /// subscribing is skipped, otherwise a read that keeps failing would loop. False when the
    /// stream ended or the task was cancelled.
    static func shouldRetry<Value: Sendable>(
        after stream: AsyncThrowingStream<DesktopObserved<Value>, any Error>
    ) async -> Bool {
        var sawSnapshot = false
        var reconnected = false
        do {
            for try await observed in stream {
                switch observed {
                case .value:
                    if sawSnapshot || reconnected { return true }
                    sawSnapshot = true
                case .stale:
                    reconnected = true
                case .current:
                    if reconnected { return true }
                case .gap:
                    return true
                }
            }
        } catch is CancellationError {
            DesktopLog.application.debug("Retry signal cancelled")
        } catch {
            DesktopLog.application.debug("Retry signal ended code=\(error: error)")
        }
        return false
    }
}
