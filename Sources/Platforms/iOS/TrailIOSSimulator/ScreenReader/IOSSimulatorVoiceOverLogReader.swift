import Foundation
import TrailIOSShared
import TrailLogging
import TrailRuntime

/// One line of `log stream --style ndjson` decoded into what the journal reads. A line that is not a JSON object with
/// an `eventMessage` (the header `log stream` prints first, a stray byte) is not an entry.
final class IOSSimulatorVoiceOverLogDecoder {
    private static let logger = TrailLogger(.ios, "simulator-voiceover-log")

    private let formatter: DateFormatter
    private var lastTime: Date?

    init() {
        formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        // `2026-12-08 10:15:22.123456-0300`, the ndjson `timestamp`.
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"
    }

    func decode(_ line: String) -> VoiceOverLogEntry? {
        guard line.hasPrefix("{") else { return nil }
        let object: [String: Any]
        do {
            guard let decoded = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                return nil
            }
            object = decoded
        } catch {
            Self.logger.debug(
                "VoiceOver log line is not JSON",
                ["error.type": .type(of: error), "error": .error(error)]
            )
            return nil
        }
        guard let message = object["eventMessage"] as? String else { return nil }
        // A timestamp this decoder cannot read keeps the line, timed like the line before it: the journal pairs lines
        // by their log times, and the host's clock would put it hundreds of ms off.
        let stamp = object["timestamp"] as? String
        let time: Date
        if let parsed = stamp.flatMap({ formatter.date(from: $0) }) {
            time = parsed
            lastTime = parsed
        } else {
            Self.logger.debug("VoiceOver log line time unreadable", ["timestamp": .private(stamp ?? "")])
            time = lastTime ?? Date()
        }
        return VoiceOverLogEntry(message: message, time: time)
    }
}

/// What VoiceOver says on the iOS Simulator, read from the log of its `vot` process: `simctl spawn <udid> log stream
/// --level debug --style ndjson --predicate 'process == "vot"'`, the same lines the physical iPhone's `vot` logs, fed
/// to the shared `VoiceOverLogJournal`. One per Session (owned by `IOSSimulatorVoiceOver`), closed with it.
///
/// Opened lazily by `start()` (call it only with VoiceOver on) and again by the next `start()` when the process
/// exited. The stream pushes: nothing polls, and no signal is made up.
actor IOSSimulatorVoiceOverLogReader {
    /// The `log stream` arguments after `simctl spawn <udid>`.
    static let logArguments = [
        "log", "stream", "--level", "debug", "--style", "ndjson", "--predicate", "process == \"vot\"",
    ]

    private static let logger = TrailLogger(.ios, "simulator-voiceover-log")

    /// What the log said; its marks survive a reopen of the process.
    nonisolated let journal: VoiceOverLogJournal

    private let deviceUDID: String
    private let xcrunPath: String
    private let launcher: any IOSSimulatorLogStreamLaunching
    /// How long `start()` waits for `log stream` to print its header (it does in well under a second).
    private let readyWait: Duration
    private let decoder = IOSSimulatorVoiceOverLogDecoder()
    private var process: (any IOSSimulatorLogStream)?
    private var pump: Task<Void, Never>?
    private var opening: Task<Void, any Error>?
    private var generation: UInt64 = 0
    private var closed = false

    init(
        deviceUDID: String,
        xcrunPath: String,
        launcher: any IOSSimulatorLogStreamLaunching = IOSSimulatorLogStreamLauncher(),
        readyWait: Duration = .seconds(3)
    ) {
        self.readyWait = readyWait
        self.deviceUDID = deviceUDID
        self.xcrunPath = xcrunPath
        self.launcher = launcher
        journal = VoiceOverLogJournal(source: deviceUDID)
    }

    /// Makes sure the log process runs (idempotent; joins an open in progress). Throws a `TrailError` when the reader
    /// is closed, its format is unknown or the process could not start.
    func start() async throws {
        if await journal.isFormatUnknown {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The simulator's VoiceOver log format is not one this version reads."
            )
        }
        guard !closed else {
            throw TrailError(code: .sessionStale, message: "The iOS Simulator VoiceOver log reader was closed.")
        }
        if process != nil { return }
        if let opening {
            try await opening.value
            return
        }
        let task = Task { try await self.open() }
        opening = task
        try await task.value
    }

    private func open() async throws {
        defer { opening = nil }
        let started = launcher.launch(
            SimulatorCommand(
                executable: xcrunPath,
                arguments: ["simctl", "spawn", deviceUDID] + Self.logArguments
            )
        )
        guard !closed else {
            started.stop()
            throw TrailError(code: .sessionStale, message: "The iOS Simulator VoiceOver log reader was closed.")
        }
        generation += 1
        let token = generation
        process = started
        let (ready, readyContinuation) = AsyncStream<Void>.makeStream()
        pump = Task { [weak self] in
            await self?.pump(started, token: token, ready: readyContinuation)
            readyContinuation.finish()
        }
        // `log stream` prints its header once it streams: until then what VoiceOver says is lost, and the first
        // command's receipt would be empty. Waits for it, bounded.
        let readyWait = readyWait
        let streaming = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in ready { return true }
                return false
            }
            group.addTask {
                do {
                    try await Task.sleep(for: readyWait)
                } catch {
                    Self.logger.debug("VoiceOver log stream ready wait cancelled", ["error.type": .type(of: error)])
                }
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        Self.logger.debug(
            "VoiceOver log stream started",
            ["device": .id(deviceUDID), "streaming": .public(streaming ? "yes" : "no")]
        )
    }

    /// Ends the process and every `changes()` stream of the journal; the Session is going away.
    func close() async {
        closed = true
        pump?.cancel()
        pump = nil
        let running = process
        process = nil
        await journal.finish()
        running?.stop()
    }

    // MARK: Pump

    private func pump(
        _ running: any IOSSimulatorLogStream,
        token: UInt64,
        ready: AsyncStream<Void>.Continuation
    ) async {
        do {
            for try await line in running.lines {
                ready.yield()
                guard token == generation, !closed else { return }
                guard let entry = decoder.decode(line) else { continue }
                await journal.ingest([entry])
                if await journal.isFormatUnknown {
                    Self.logger.debug(
                        "VoiceOver log format unknown on the simulator; the log stream is closed",
                        ["device": .id(deviceUDID)]
                    )
                    await end(running, token: token)
                    return
                }
            }
        } catch {
            if !(error is CancellationError) {
                Self.logger.debug(
                    "VoiceOver log stream failed",
                    ["device": .id(deviceUDID), "error.type": .type(of: error), "error": .error(error)]
                )
            }
        }
        guard token == generation, !closed else { return }
        Self.logger.debug("VoiceOver log stream ended; the next start reopens it", ["device": .id(deviceUDID)])
        process = nil
        pump = nil
        running.stop()
        await journal.sourceEnded()
    }

    private func end(_ running: any IOSSimulatorLogStream, token: UInt64) async {
        if token == generation {
            process = nil
            pump = nil
        }
        running.stop()
    }
}
