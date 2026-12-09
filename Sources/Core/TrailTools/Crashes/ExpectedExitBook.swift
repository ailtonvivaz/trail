import Foundation

/// Exits Trail itself asked for: `terminate`, `reset`, `uninstall`, a relaunch, a Tool that
/// restarts the app. The traild opens an entry before acting and settles it when the operation
/// returns; an exit inside an entry's window is never a crash.
public struct ExpectedExitBook: Sendable {
    public struct Token: Hashable, Sendable {
        let value: UInt64
    }

    /// An entry left open (its operation never settled it) stops covering after this long.
    public static let maximumOpenSeconds: TimeInterval = 300
    /// The exit is noticed slightly before the request is recorded only by clock skew between
    /// sources; this much earlier still counts.
    public static let leadSeconds: TimeInterval = 1
    public static let defaultGraceSeconds: TimeInterval = 2

    private struct Entry: Sendable {
        /// Nil: every app of the device (a device restart, an erase).
        let applicationID: String?
        let from: Date
        var until: Date?
    }

    private var entries: [UInt64: Entry] = [:]
    private var nextToken: UInt64 = 1

    public init() {}

    public mutating func begin(applicationID: String?, at date: Date) -> Token {
        let token = Token(value: nextToken)
        nextToken += 1
        entries[token.value] = Entry(applicationID: applicationID, from: date, until: nil)
        return token
    }

    /// The operation returned: its exits are expected for `grace` more seconds.
    public mutating func settle(_ token: Token, at date: Date, grace: TimeInterval = defaultGraceSeconds) {
        entries[token.value]?.until = date.addingTimeInterval(grace)
    }

    /// Whether an exit of `applicationID` at `date` was asked for. An exit whose app is unknown is
    /// covered only by a device-wide entry.
    ///
    /// Only a process that already ran when Trail asked is covered: one that started after the
    /// request began (the relaunched app, an app opened during an install) and then dies is a
    /// crash. `processStartedAt` nil means the start was never seen (the process predates the
    /// watch), so it ran before any request the watch saw.
    public func covers(applicationID: String?, processStartedAt: Date?, at date: Date) -> Bool {
        entries.values.contains { entry in
            let start = entry.from.addingTimeInterval(-Self.leadSeconds)
            let end = entry.until ?? entry.from.addingTimeInterval(Self.maximumOpenSeconds)
            guard date >= start, date <= end else { return false }
            if let processStartedAt, processStartedAt > entry.from { return false }
            guard let expected = entry.applicationID else { return true }
            return expected == applicationID
        }
    }

    /// Forgets entries whose window ended before `date`.
    public mutating func prune(before date: Date) {
        entries = entries.filter { _, entry in
            let end = entry.until ?? entry.from.addingTimeInterval(Self.maximumOpenSeconds)
            return end >= date
        }
    }

    public var isEmpty: Bool { entries.isEmpty }
}
