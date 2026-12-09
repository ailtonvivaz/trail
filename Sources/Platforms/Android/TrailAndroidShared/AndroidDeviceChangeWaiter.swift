import Foundation

/// A source of "adb's device list changed" signals: one stream per call, one element per change
/// (`AndroidAdbDeviceTracker.changes()` in production, a scripted stream in tests).
public typealias AndroidDeviceListChanges = @Sendable () -> AsyncStream<Void>

/// Lets a start or restart sleep until adb's device list changes, instead of reading it on a
/// fixed beat. It follows one change stream for its lifetime (open it before the first read so a
/// change between the read and the wait is not lost) and coalesces signals: a signal that arrives
/// while nobody waits makes the next `wait` return at once. Call `stop` when done: that drops
/// the stream and, with it, the tracker's socket.
package final class AndroidDeviceChangeWaiter: Sendable {
    private let latch: AndroidDeviceChangeLatch
    private let pump: Task<Void, Never>

    package init(changes: AsyncStream<Void>) {
        let latch = AndroidDeviceChangeLatch()
        self.latch = latch
        pump = Task {
            for await _ in changes {
                await latch.signal()
            }
        }
    }

    /// Returns on the next signal, after `timeoutNanoseconds`, or when the caller is cancelled
    /// (the caller checks cancellation itself).
    package func wait(timeoutNanoseconds: UInt64) async {
        await latch.wait(timeoutNanoseconds: timeoutNanoseconds)
    }

    package func stop() {
        pump.cancel()
    }
}

/// One-waiter, coalescing signal with a timeout.
actor AndroidDeviceChangeLatch {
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
