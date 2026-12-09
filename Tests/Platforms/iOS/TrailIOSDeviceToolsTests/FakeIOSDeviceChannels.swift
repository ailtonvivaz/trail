import Foundation
import Synchronization
import TrailIOSDevice

/// A fake of the termination channel (`IOSDeviceServices.openTerminationMonitor`). Wrap or forward
/// from a test's own `IOSDeviceServices` fake; the existing fakes keep the protocol's default
/// (`.unsupported`) and need nothing.
final class FakeIOSDeviceChannels: Sendable {
    final class Channel: IOSDeviceChannel, Sendable {
        private let closedFlag = Mutex(false)
        var isClosed: Bool { closedFlag.withLock { $0 } }
        func close() async throws { closedFlag.withLock { $0 = true } }
    }

    private struct State {
        var terminationHandlers: [UInt32: @Sendable (IOSDeviceChannelEvent) -> Void] = [:]
        var channels: [Channel] = []
        var failure: IOSDeviceServiceFailure?
    }

    private let state = Mutex(State())

    var channels: [Channel] { state.withLock { $0.channels } }
    var watchedPids: [UInt32] { state.withLock { Array($0.terminationHandlers.keys).sorted() } }

    func openTerminationMonitor(
        pid: UInt32,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            let channel = Channel()
            state.channels.append(channel)
            state.terminationHandlers[pid] = events
            return channel
        }
    }

    /// The device reports `pid` ended: one element, then `.ended`.
    func terminate(
        pid: UInt32,
        signal: Int32? = 9,
        coreDump: Bool? = false,
        exitCode: Int32? = nil
    ) {
        let handler = state.withLock { $0.terminationHandlers[pid] }
        let fields = [
            "\"pid\":\(pid)",
            "\"terminatingSignal\":\(signal.map(String.init) ?? "null")",
            "\"wasCoreDumpCreated\":\(coreDump.map { $0 ? "true" : "false" } ?? "null")",
            "\"exitCode\":\(exitCode.map(String.init) ?? "null")",
        ].joined(separator: ",")
        handler?(.element(Data("{\(fields)}".utf8)))
        handler?(.ended(nil))
    }

    /// The channel of `pid` ends with no status (the link dropped): the last event of a channel that was not closed.
    func drop(pid: UInt32, failure: IOSDeviceServiceFailure? = .other("link dropped")) {
        let handler = state.withLock { $0.terminationHandlers[pid] }
        handler?(.ended(failure))
    }
}
