import Foundation

/// A source of "CoreSimulator's device set changed" signals: one stream per call, one element
/// per change (`IOSSimulatorDeviceSetWatcher.changes()` in production, a scripted stream in
/// tests). The watcher does not say which device changed, so a consumer re-reads its own device.
typealias IOSSimulatorStateChanges = @Sendable () -> AsyncStream<Void>

/// Lets a stop sleep until the device set changes (a shutdown rewrites the device's
/// `device.plist` `state`), instead of reading it on a fixed beat. It follows one change stream
/// for its lifetime (open it before the action that causes the change, so a change between the
/// read and the wait is not lost) and coalesces signals: one that arrives while nobody waits makes
/// the next `wait` return at once. Call `stop` when done: that drops the stream and its
/// descriptors.
final class IOSSimulatorStateChangeWaiter: Sendable {
    private let latch = IOSSimulatorStateChangeLatch()
    private let pump: Task<Void, Never>

    init(changes: AsyncStream<Void>) {
        let latch = latch
        pump = Task {
            for await _ in changes {
                await latch.signal()
            }
        }
    }

    /// Returns on the next signal, after `timeoutNanoseconds` (the safety net), or when the
    /// caller is cancelled (the caller checks cancellation itself).
    func wait(timeoutNanoseconds: UInt64) async {
        await latch.wait(timeoutNanoseconds: timeoutNanoseconds)
    }

    func stop() {
        pump.cancel()
    }
}

/// One-waiter, coalescing signal with a timeout.
actor IOSSimulatorStateChangeLatch {
    private var pending = false
    private var waiter: (token: UInt64, continuation: CheckedContinuation<Void, Never>)?
    private var nextToken: UInt64 = 0

    func signal() {
        if let current = waiter {
            waiter = nil
            current.continuation.resume()
        } else {
            pending = true
        }
    }

    func wait(timeoutNanoseconds: UInt64) async {
        if pending {
            pending = false
            return
        }
        guard !Task.isCancelled else { return }
        nextToken &+= 1
        let token = nextToken
        let timer = Task {
            do {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
            } catch {
                return // Cancelled: the wait ended by signal or cancellation, nothing to expire.
            }
            await self.expire(token)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiter = (token, continuation)
            }
        } onCancel: {
            Task { await self.expire(token) }
        }
        timer.cancel()
    }

    private func expire(_ token: UInt64) {
        guard let current = waiter, current.token == token else { return }
        waiter = nil
        current.continuation.resume()
    }
}
