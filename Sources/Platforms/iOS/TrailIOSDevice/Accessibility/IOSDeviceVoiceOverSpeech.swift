import Foundation
import TrailIOSShared
import TrailLogging

/// Why the VoiceOver speech and cursor reader cannot read the device.
public struct IOSDeviceVoiceOverSpeechFailure: Error, Equatable, Sendable, CustomStringConvertible {
    public enum Reason: Equatable, Sendable {
        /// No `VoiceOverTouch.app/vot` process runs (VoiceOver is off, or just toggled).
        case votNotRunning
        /// The process list or the log stream could not be read or opened.
        case streamFailed(String)
        /// Lines carry the VoiceOver markers but none matched what this reader knows: the device's format changed.
        case formatUnknown
    }

    public let reason: Reason

    public init(_ reason: Reason) { self.reason = reason }

    public var description: String {
        switch reason {
        case .votNotRunning: "VoiceOver is not running on the device (no vot process)."
        case .streamFailed(let detail): "The VoiceOver log stream failed: \(detail)"
        case .formatUnknown: "The device's VoiceOver log format is not one this version reads."
        }
    }
}

/// What VoiceOver says and where its cursor is on a physical iPhone or iPad, read from the log of the `vot` process
/// (`os_trace_relay` filtered on the device by its pid). One per connection generation (an attachment), closed in the
/// connection's teardown. Nothing polls: the stream is opened by `start()` and pushes lines.
///
/// This is only the source adapter: it finds `vot`, opens the stream, decodes each batch and feeds the lines to the
/// platform-neutral `VoiceOverLogJournal` (`TrailIOSShared`), which the iOS Simulator reader feeds the same way. The
/// journal keeps the phrases, announcements, cursor, marks and origin; the process list is read once per open.
public actor IOSDeviceVoiceOverSpeech {
    /// The executable suffix of VoiceOver's process.
    static let votExecutableSuffix = "VoiceOverTouch.app/vot"

    private static let logger = TrailLogger(.ios, "voiceover-speech")

    typealias Services = @Sendable () throws -> any IOSDeviceServices
    typealias Logs = @Sendable () throws -> any IOSDeviceLogServices

    private let device: String
    private let services: Services
    private let logs: Logs
    /// What the stream said; shared with the simulator's reader.
    private let journal: VoiceOverLogJournal
    private var channel: (any IOSDeviceChannel)?
    private var consumer: Task<Void, Never>?
    private var opening: Task<Void, any Error>?
    private var streamToken: UInt64 = 0
    private var closed = false

    init(device: String, services: @escaping Services, logs: @escaping Logs) {
        self.device = device
        self.services = services
        self.logs = logs
        journal = VoiceOverLogJournal(source: device)
    }

    /// The reader of this connection's generation, created on first use over its device and log services. Captures
    /// the services, not the connection: no cycle.
    public static func attached(to connection: any IOSDeviceStateToolsConnection) -> IOSDeviceVoiceOverSpeech {
        connection.attachments.value(IOSDeviceVoiceOverSpeech.self) {
            IOSDeviceVoiceOverSpeech(
                device: connection.udid,
                services: { try connection.deviceServices() },
                logs: { try connection.logServices() }
            )
        }
    }

    // MARK: Start

    /// Makes sure the `vot` log stream is open (idempotent; joins an open in progress). Call it only with VoiceOver
    /// on. Throws `IOSDeviceVoiceOverSpeechFailure`.
    public func start() async throws {
        if await journal.isFormatUnknown { throw IOSDeviceVoiceOverSpeechFailure(.formatUnknown) }
        guard !closed else { return }
        if channel != nil { return }
        if let opening {
            try await opening.value
            return
        }
        let task = Task { try await self.openStream() }
        opening = task
        try await task.value
    }

    private func openStream() async throws {
        defer { opening = nil }
        let processes: [IOSDeviceProcess]
        let logServices: any IOSDeviceLogServices
        do {
            processes = try await services().runningProcesses()
            logServices = try logs()
        } catch {
            Self.logger.debug(
                "VoiceOver speech reader could not list the device processes",
                ["device": .id(device), "error.type": .type(of: error), "error": .error(error)]
            )
            throw IOSDeviceVoiceOverSpeechFailure(.streamFailed(Self.describe(error)))
        }
        guard let vot = processes.first(where: { $0.executable?.hasSuffix(Self.votExecutableSuffix) == true }) else {
            Self.logger.debug("VoiceOver speech reader found no vot process", ["device": .id(device)])
            throw IOSDeviceVoiceOverSpeechFailure(.votNotRunning)
        }
        streamToken += 1
        let token = streamToken
        // The callback runs on the generation's thread and must not block: it only queues, in order, for the actor.
        let (events, continuation) = AsyncStream<IOSDeviceChannelEvent>.makeStream()
        let opened: any IOSDeviceChannel
        do {
            opened = try await logServices.openLogStream(pid: vot.pid) { event in
                continuation.yield(event)
                if case .ended = event { continuation.finish() }
            }
        } catch {
            continuation.finish()
            Self.logger.debug(
                "VoiceOver speech reader could not open the vot log stream",
                ["device": .id(device), "pid": .public(vot.pid), "error.type": .type(of: error), "error": .error(error)]
            )
            throw IOSDeviceVoiceOverSpeechFailure(.streamFailed(Self.describe(error)))
        }
        guard !closed else {
            continuation.finish()
            await Self.close(opened, device: device, why: "the reader closed while opening")
            return
        }
        channel = opened
        consumer = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                await self.ingest(event, token: token)
            }
        }
    }

    // MARK: Reading

    /// The phrases after `mark` (all kept ones for `nil`) and the mark to read from next (the largest issued; `mark`
    /// itself when nothing is newer).
    public func speech(since mark: UInt64?) async -> (phrases: [VoiceOverPhrase], next: UInt64) {
        await journal.speech(since: mark)
    }

    /// The announcements apps posted after `mark` (all kept ones for `nil`) and the mark to read from next; the same
    /// meaning as `speech(since:)`, with its own marks.
    public func announcements(since mark: UInt64?) async -> (items: [VoiceOverAnnouncement], next: UInt64) {
        await journal.announcements(since: mark)
    }

    /// The last element VoiceOver focused since the stream opened; `nil` when none was seen.
    public func cursor() async -> VoiceOverCursor? { await journal.cursor() }

    /// One signal per phrase batch, announcement or new cursor, and when the stream ended. Finishes on `close()`.
    public func changes() async -> AsyncStream<Void> { await journal.changes() }

    /// Ends the stream and every `changes()` stream. The connection's teardown calls it before the tunnel closes.
    public func close() async {
        closed = true
        consumer?.cancel()
        consumer = nil
        opening?.cancel()
        let open = channel
        channel = nil
        await journal.finish()
        if let open { await Self.close(open, device: device, why: "the reader closed") }
    }

    // MARK: Ingest

    private func ingest(_ event: IOSDeviceChannelEvent, token: UInt64) async {
        guard token == streamToken, !closed else { return }
        switch event {
        case .element(let data):
            let batch: IOSDeviceLogBatch
            do {
                batch = try IOSDeviceLogBatch.decode(data)
            } catch {
                Self.logger.debug(
                    "VoiceOver speech reader could not decode a log batch",
                    ["device": .id(device), "error.type": .type(of: error), "error": .error(error)]
                )
                return
            }
            if batch.dropped > 0 {
                Self.logger.debug(
                    "VoiceOver speech reader lost log entries",
                    ["device": .id(device), "dropped": .public(batch.dropped)]
                )
            }
            await apply(batch)
        case .ended(let reason):
            channel = nil
            consumer = nil
            Self.logger.debug(
                "VoiceOver log stream ended; the next start reopens it",
                ["device": .id(device), "failure": .private(reason?.message ?? "closed")]
            )
            await journal.sourceEnded()
        case .issue(let description):
            Self.logger.debug(
                "VoiceOver log stream event not understood",
                ["device": .id(device), "detail": .private(description)]
            )
        }
    }

    private func apply(_ batch: IOSDeviceLogBatch) async {
        await journal.ingest(batch.entries.map {
            VoiceOverLogEntry(
                message: $0.message,
                time: Date(timeIntervalSince1970: Double($0.timestampMicros) / 1_000_000)
            )
        })
        if await journal.isFormatUnknown, let open = channel {
            channel = nil
            consumer?.cancel()
            consumer = nil
            await Self.close(open, device: device, why: "the log format is unknown")
        }
    }

    // MARK: Helpers

    private static func describe(_ error: any Error) -> String {
        if let failure = error as? IOSDeviceServiceFailure { return failure.message }
        return String(describing: error)
    }

    private static func close(_ channel: any IOSDeviceChannel, device: String, why: String) async {
        do {
            try await channel.close()
        } catch {
            logger.debug(
                "VoiceOver log channel close failed",
                ["device": .id(device), "why": .private(why), "error.type": .type(of: error), "error": .error(error)]
            )
        }
    }
}
