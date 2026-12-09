import Foundation
import Observation
import TrailLogging

/// Follows whether the device shows a screen hidden from captures (Android `FLAG_SECURE`), so
/// the mirror can say what is behind its black frames. The canvas holds `watch()` while an
/// Android workspace is ready and its mirror is live; leaving cancels it.
@MainActor
@Observable
final class ProtectedScreenController {
    /// The protected screen in front; nil when nothing is hidden or nothing is being watched.
    private(set) var screen: DesktopProtectedScreen?
    /// The mirror shows this device's protected screens (the Android Emulator): there is nothing
    /// to stand in for, so watching stops and no notice shows (enrolling included).
    private(set) var isShownByMirror = false
    /// Called when the device reads unprotected after a protected screen. The stream's deltas
    /// after a secure window do not bring the picture back (measured on API 36: the mirror stays
    /// black until an IDR), so the mirror asks for a keyframe here.
    @ObservationIgnored var onProtectedScreenLeft: (@MainActor () -> Void)?
    /// Waiting for the next reading (`nextRead()`), by waiter id.
    @ObservationIgnored private var readWaiters: [UInt64: CheckedContinuation<DesktopProtectedScreen?, Never>] = [:]
    @ObservationIgnored private var nextWaiterID: UInt64 = 0
    /// Drops a screen the daemon has not been able to read for a while (see `failuresBeforeClearing`).
    @ObservationIgnored private var failureGrace: Task<Void, Never>?
    /// Tells a grace that ended apart from the one running now (an injected sleep may ignore
    /// cancellation).
    @ObservationIgnored private var failureGraceID: UInt64 = 0
    @ObservationIgnored private var isWatching = false

    private let deviceID: String
    private let service: any DesktopProtectedScreenServicing
    /// How long `nextRead()` waits for a pushed change before taking the standing screen as the
    /// answer: the daemon's signal latency, or its one-second cadence while the Runner is down,
    /// plus the read itself.
    private let cadence: Duration
    /// Reads' worth of failure (`failuresBeforeClearing` × `cadence`) before a stale screen is
    /// dropped: one dropped read keeps the notice steady, a daemon that stopped answering does not
    /// keep it forever. The daemon pushes an unchanged failure once, so this counts time, not
    /// readings.
    private let failuresBeforeClearing: Int
    private let sleep: @Sendable (Duration) async throws -> Void

    init(
        deviceID: String,
        service: any DesktopProtectedScreenServicing,
        cadence: Duration = .seconds(2),
        failuresBeforeClearing: Int = 3,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        precondition(cadence > .zero)
        precondition(failuresBeforeClearing > 0)
        self.deviceID = deviceID
        self.service = service
        self.cadence = cadence
        self.failuresBeforeClearing = failuresBeforeClearing
        self.sleep = sleep
    }

    /// Follows the daemon's `protectedScreen` observation until the calling task is cancelled (a
    /// view's `.task`). Only a change is published, so the screen does not redraw on every reading.
    func watch() async {
        guard !isShownByMirror else { return }
        isWatching = true
        defer {
            isWatching = false
            endFailureGrace()
            publish(nil)
            resumeReadWaiters(with: nil)
        }
        do {
            for try await observed in await service.observeProtectedScreen(deviceID: deviceID) {
                try Task.checkCancellation()
                switch observed {
                case let .value(.success(.hidden(read))):
                    show(read)
                    resumeReadWaiters(with: read)
                case .value(.success(.shownByMirror)):
                    isShownByMirror = true
                    DesktopLog.runtime.info(
                        "The mirror shows protected screens; not watching device=\(self.deviceID, privacy: .id)"
                    )
                    return
                case let .value(.failure(error)):
                    DesktopLog.runtime.debug(
                        "Protected screen read failed device=\(self.deviceID, privacy: .id) error=\(error: error)"
                    )
                    beginFailureGrace()
                case let .stale(error):
                    // The daemon is out of reach while the client reconnects: the same as failed reads.
                    DesktopLog.runtime.debug(
                        "Protected screen observation stale device=\(self.deviceID, privacy: .id) code=\(error: error)"
                    )
                    beginFailureGrace()
                case .current:
                    // Reconnected and nothing changed: the screen shown is still the device's. It
                    // may predate a waiter's action, so `nextRead()` keeps waiting (its finite
                    // read answers).
                    endFailureGrace()
                case .gap:
                    DesktopLog.runtime.debug(
                        "Protected screen observation reported a gap device=\(self.deviceID, privacy: .id)"
                    )
                }
            }
            DesktopLog.runtime.debug(
                "Protected screen observation ended device=\(self.deviceID, privacy: .id)"
            )
        } catch is CancellationError {
            DesktopLog.runtime.debug(
                "Protected screen watch ended device=\(self.deviceID, privacy: .id)"
            )
        } catch {
            DesktopLog.runtime.debug(
                "Protected screen observation failed device=\(self.deviceID, privacy: .id) error=\(error: error)"
            )
        }
    }

    /// The screen once the daemon pushes a change after this call, after an action that should
    /// change it: what the notice waits on instead of a fixed time. The daemon reads on the
    /// device's screen change signal (or every second while the Runner is down, a locked device),
    /// so no push within `cadence` means the screen stayed: then the standing screen is the
    /// answer. The Desktop never reads the device itself. Resumes with nil when the watch ends.
    func nextRead() async -> DesktopProtectedScreen? {
        guard isWatching else { return screen }
        nextWaiterID &+= 1
        let id = nextWaiterID
        let sleep = self.sleep
        let cadence = self.cadence
        let deviceID = self.deviceID
        let fallback = Task { [weak self] in
            do {
                try await sleep(cadence)
            } catch {
                DesktopLog.runtime.debug(
                    "Protected screen read wait cancelled device=\(deviceID, privacy: .id)"
                )
                return
            }
            self?.answerWithStandingScreen(id)
        }
        let read = await withCheckedContinuation { readWaiters[id] = $0 }
        fallback.cancel()
        return read
    }

    /// No push answered waiter `id` within `cadence`: the screen did not change.
    private func answerWithStandingScreen(_ id: UInt64) {
        readWaiters.removeValue(forKey: id)?.resume(returning: screen)
    }

    /// Shows one successful reading: a protected screen that went asks the mirror for its picture.
    private func show(_ read: DesktopProtectedScreen?) {
        endFailureGrace()
        let left = screen != nil && read == nil
        publish(read)
        if left { onProtectedScreenLeft?() }
    }

    /// Answers every waiter with this reading.
    private func resumeReadWaiters(with read: DesktopProtectedScreen?) {
        let due = readWaiters.values
        readWaiters.removeAll()
        due.forEach { $0.resume(returning: read) }
    }

    /// Starts the wait after which a screen nobody could read again is dropped; a running wait
    /// keeps its start (the failure did not end).
    private func beginFailureGrace() {
        guard failureGrace == nil else { return }
        failureGraceID &+= 1
        let id = failureGraceID
        let sleep = self.sleep
        let grace = cadence * failuresBeforeClearing
        let deviceID = self.deviceID
        failureGrace = Task { [weak self] in
            do {
                try await sleep(grace)
            } catch {
                DesktopLog.runtime.debug(
                    "Protected screen failure grace ended early device=\(deviceID, privacy: .id)"
                )
                return
            }
            guard let self, self.failureGraceID == id, self.failureGrace != nil else { return }
            DesktopLog.runtime.debug(
                "Protected screen unreadable past the grace; dropping it device=\(deviceID, privacy: .id)"
            )
            self.failureGrace = nil
            self.publish(nil)
        }
    }

    private func endFailureGrace() {
        failureGrace?.cancel()
        failureGrace = nil
        failureGraceID &+= 1
    }

    private func publish(_ read: DesktopProtectedScreen?) {
        guard read != screen else { return }
        DesktopLog.runtime.debug(
            "Protected screen changed device=\(self.deviceID, privacy: .id) screen=\(String(describing: read), privacy: .private)"
        )
        screen = read
    }
}
