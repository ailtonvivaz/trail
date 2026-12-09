import Foundation
import Synchronization
import TrailRuntime

/// One slim boot Trail started and has not yet undone.
public struct SlimJournalEntry: Codable, Hashable, Sendable {
    public let udid: String
    public let runtimeBuild: String
    public let mutation: SimulatorOverrideMutation
    public let recordedAt: Date

    public init(
        udid: String,
        runtimeBuild: String,
        mutation: SimulatorOverrideMutation,
        recordedAt: Date = Date()
    ) {
        self.udid = udid
        self.runtimeBuild = runtimeBuild
        self.mutation = mutation
        self.recordedAt = recordedAt
    }
}

/// The promise that nothing Trail writes into a Simulator outlives Trail.
///
/// A slim boot writes the override store, boots, and then clears the disabled bits from the
/// running `launchd_sim` so the store it rewrites at shutdown is a stock one. Between those two
/// moments the device is the only place that remembers, and a daemon that dies there would leave
/// a Simulator that is also slim in Xcode — the one thing the owner asked never to happen.
///
/// So the intent goes to disk first and is cleared last. A crash leaves an entry that says more
/// than was done; undoing it is idempotent, so that is the safe direction to be wrong in.
public final class SlimJournal: Sendable {
    private let fileURL: URL
    private let lock = Mutex<Void>(())

    public init(directory: URL) {
        fileURL = directory.appendingPathComponent("simulator-slim-journal.json", isDirectory: false)
    }

    public var url: URL { fileURL }

    public func entries() -> [SlimJournalEntry] {
        lock.withLock { _ in readEntries() }
    }

    public func entry(udid: String) -> SlimJournalEntry? {
        lock.withLock { _ in readEntries().first { $0.udid == udid } }
    }

    /// Records the intent before the store is written. One entry per device: a second slim boot
    /// of the same device replaces the first, because the store is shared.
    public func record(_ entry: SlimJournalEntry) throws {
        try lock.withLock { _ in
            var entries = readEntries().filter { $0.udid != entry.udid }
            entries.append(entry)
            try writeEntries(entries)
        }
    }

    /// Clears a device's entry once its slim boot has been undone.
    public func clear(udid: String) throws {
        try lock.withLock { _ in
            let entries = readEntries()
            let remaining = entries.filter { $0.udid != udid }
            guard remaining.count != entries.count else { return }
            try writeEntries(remaining)
        }
    }

    private func readEntries() -> [SlimJournalEntry] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode([SlimJournalEntry].self, from: Data(contentsOf: fileURL))
        } catch {
            // A journal Trail cannot read is worse than none: report it and keep going, so a
            // corrupt file never blocks a boot. The device's own state still drives recovery.
            IOSSimulatorLog.runtime.debug(
                "Could not read the slim journal at \(self.fileURL.path, privacy: .private); cause=\(error: error)"
            )
            return []
        }
    }

    private func writeEntries(_ entries: [SlimJournalEntry]) throws {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(entries).write(to: fileURL, options: .atomic)
        } catch {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Could not record the Simulator slim journal.",
                details: [.init(key: "cause", value: String(describing: error))]
            )
        }
    }
}

/// What a recovery pass did for one device.
public struct SlimJournalRecovery: Hashable, Sendable {
    public enum Outcome: String, Hashable, Sendable {
        /// The device was booted, so the disabled bits were cleared in the running guest.
        case enabledInRunningGuest
        /// The device was shut down, so Trail's own entries were taken out of its store.
        case revertedInStore
        /// Nothing was left to undo.
        case alreadyClean
        /// The undo did not complete; the entry stays for the next pass.
        case failed
    }

    public let udid: String
    public let outcome: Outcome
    public let failures: [SimulatorLaunchdOutcome.Failure]

    public init(
        udid: String,
        outcome: Outcome,
        failures: [SimulatorLaunchdOutcome.Failure] = []
    ) {
        self.udid = udid
        self.outcome = outcome
        self.failures = failures
    }
}
