import Foundation
import TrailAndroidShared
import TrailRuntime

/// The keyboard Trail plugs into an Emulator for TalkBack's shortcuts with the Meta key, which the
/// Emulator's own keyboard does not have. It is plugged on the first shortcut and stays: plugging takes
/// longer than most phrases, so a keyboard per shortcut would let TalkBack finish each one.
actor AndroidEmulatorTalkBackKeyboard {
    static let name = "Trail keyboard"
    /// Time for `InputReader` to use a keyboard it already lists.
    static let settle: Duration = .milliseconds(350)
    private static let reportGapMilliseconds = 10
    private static let plugTimeout: Duration = .seconds(5)

    private let open: @Sendable () -> any AndroidCommandPipe
    private let isListed: @Sendable () async throws -> Bool
    private let sleep: @Sendable (Duration) async throws -> Void
    private var plugged: (any AndroidCommandPipe)?
    private var plugging: Task<any AndroidCommandPipe, any Error>?

    init(
        open: @escaping @Sendable () -> any AndroidCommandPipe,
        isListed: @escaping @Sendable () async throws -> Bool,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.open = open
        self.isListed = isListed
        self.sleep = sleep
    }

    func send(_ shortcut: AndroidTalkBackShortcut) async throws {
        let reports = try AndroidUHIDKeyboard.reports(for: shortcut)
        let keyboard = try await plug()
        // One write: a cancelled command never leaves a key held.
        try keyboard.write(Self.chordEvents(reports))
        try await sleep(.milliseconds(Self.reportGapMilliseconds * reports.count))
        // Never sent again: part of the chord may have arrived.
        if let ending = keyboard.ending { throw Self.failure(ending) }
    }

    /// Starts plugging the keyboard, without waiting for it.
    func prepare() {
        guard plugged == nil, plugging == nil else { return }
        // Started here, not in the task: an `unplug` right after finds it.
        let task = startPlugging()
        Task {
            do {
                _ = try await finish(task)
            } catch {
                // The first shortcut plugs it again and reports what fails.
                AndroidLog.device.debug("TalkBack keyboard not ready ahead of time", ["error": .error(error)])
            }
        }
    }

    func unplug() async {
        let task = plugging
        let keyboard = plugged
        plugging = nil
        plugged = nil
        task?.cancel()
        await keyboard?.close()
        // It may have finished plugging before the cancel reached it.
        if case let .success(late)? = await task?.result { await late.close() }
    }

    private func plug() async throws -> any AndroidCommandPipe {
        if let plugged, plugged.ending == nil { return plugged }
        return try await finish(plugging ?? startPlugging())
    }

    private func finish(_ task: Task<any AndroidCommandPipe, any Error>) async throws -> any AndroidCommandPipe {
        do {
            let keyboard = try await task.value
            // After an `unplug` the keyboard is closed and no longer the one in use.
            if plugging == task {
                plugging = nil
                plugged = keyboard
            }
            return keyboard
        } catch {
            if plugging == task { plugging = nil }
            throw error
        }
    }

    private func startPlugging() -> Task<any AndroidCommandPipe, any Error> {
        let task = Task { [open, isListed, sleep] in
            let keyboard = open()
            do {
                try keyboard.write(Self.registerEvent)
                let deadline = ContinuousClock.now + Self.plugTimeout
                while try await !isListed() {
                    if let ending = keyboard.ending { throw Self.failure(ending) }
                    guard ContinuousClock.now < deadline else { throw Self.failure("not listed") }
                    try await sleep(.milliseconds(50))
                }
                try await sleep(Self.settle)
                return keyboard
            } catch {
                await keyboard.close()
                throw error
            }
        }
        plugging = task
        return task
    }

    /// Android's hid tool reads a sequence of events and removes the keyboard at the end of its input,
    /// including when the Session goes away.
    static let registerEvent: String = {
        let descriptor = AndroidUHIDKeyboard.reportDescriptor.map(String.init).joined(separator: ",")
        return #"{"id":1,"command":"register","name":"\#(name)","vid":0,"pid":0,"bus":"USB","descriptor":[\#(descriptor)]}"#
            + "\n"
    }()

    static func chordEvents(_ reports: [Data]) -> String {
        reports.map { report in
            let bytes = report.map(String.init).joined(separator: ",")
            return #"{"id":1,"command":"report","report":[\#(bytes)]}"# + "\n"
                + #"{"id":1,"command":"delay","duration":\#(reportGapMilliseconds)}"# + "\n"
        }.joined()
    }

    private static func failure(_ ending: String) -> TrailError {
        TrailError(
            code: .inputUnsupported,
            message: "The emulator could not send the TalkBack shortcut.",
            details: [.init(key: "keyboard", value: ending)]
        )
    }
}
