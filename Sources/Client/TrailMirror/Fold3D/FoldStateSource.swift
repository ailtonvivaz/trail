import TrailLogging
import Foundation

/// Where a client learns that a foldable's fold may have changed outside it (the CLI, Device Hub,
/// another client): a pose can change without changing the stream's shape (laptop and open tall
/// share it). The driver owns the reading and its gates; a source only says when one is due.
///
/// `ObservedFoldStateSource` follows the daemon's `fold` topic (`/v0/observations`), for Trail
/// Desktop and Trail Remote alike. `PollingFoldStateSource` remains only for a service without
/// the channel (tests).
@MainActor
public protocol FoldStateSource: AnyObject {
    /// Starts following the fold for `driver` (a second start while following is ignored).
    func start(following driver: FoldDeviceDriver)
    func stop()
}

/// Follows the device's fold as the daemon pushes it: no timer in the client.
@MainActor
public final class ObservedFoldStateSource: FoldStateSource {
    private var task: Task<Void, Never>?

    public init() {}

    public var isFollowing: Bool { task != nil }

    public func start(following driver: FoldDeviceDriver) {
        guard task == nil else { return }
        let observations = driver.foldObservations()
        task = Task { [weak driver] in
            do {
                for try await observation in observations {
                    guard let driver else { return }
                    driver.observed(observation)
                }
                MirrorLog.fold.debug("Fold watch stream ended")
            } catch is CancellationError {
                MirrorLog.fold.debug("Fold watch ended")
            } catch {
                MirrorLog.fold.debug("Fold watch failed code=\(error: error)")
            }
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
    }
}

/// Re-reads the fold every `interval` while the driver takes a reading (`acceptsFoldReading`:
/// shown, ready, and nothing of the client's own in flight).
@MainActor
public final class PollingFoldStateSource: FoldStateSource {
    public static let defaultInterval: Duration = .milliseconds(500)

    private let interval: Duration
    private var task: Task<Void, Never>?

    public init(interval: Duration = PollingFoldStateSource.defaultInterval) {
        self.interval = interval
    }

    public var isFollowing: Bool { task != nil }

    public func start(following driver: FoldDeviceDriver) {
        start(following: driver) { [interval] in try await Task.sleep(for: interval) }
    }

    @discardableResult
    func start(
        following driver: FoldDeviceDriver,
        waitForTick: @escaping @MainActor () async throws -> Void
    ) -> Task<Void, Never> {
        if let task { return task }
        let watch = Task { [weak driver] in
            while !Task.isCancelled {
                do {
                    try await waitForTick()
                    // stop() can run after the timer fires but before the main actor resumes.
                    try Task.checkCancellation()
                } catch {
                    MirrorLog.fold.debug("Fold watch ended")
                    return
                }
                guard let driver else { return }
                guard driver.acceptsFoldReading else { continue }
                driver.refresh()
            }
        }
        task = watch
        return watch
    }

    public func stop() {
        task?.cancel()
        task = nil
    }
}
