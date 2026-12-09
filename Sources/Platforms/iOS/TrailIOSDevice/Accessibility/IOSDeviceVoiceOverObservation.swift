import Foundation
import TrailIOSShared
import Synchronization
import TrailLogging

/// Whether VoiceOver is on, on a physical iPhone or iPad, kept by push (B24 / G1: no poll, no read per touch).
///
/// The device posts the Darwin notification `com.apple.accessibility.cache.vot` once per VoiceOver toggle;
/// it carries no value. This reads `getvoiceover` once on first use,
/// then again only when that notification arrives (through the generation's notification channel, the same one the
/// settings and inventory signals use). Trail's own switches write through `record(_:)`.
///
/// Lives in the connection's `attachments`, so it ends with the generation. The channel opens before the first read
/// (a toggle between them is not lost). When the channel ends (the generation went away) the answer becomes unknown:
/// the next use opens the channel again and reads once. A channel that cannot open is logged and the answer is read
/// from the device on every use instead of cached, since nothing would tell it went stale.
public final class IOSDeviceVoiceOverObservation: Sendable {
    /// The Darwin notification the accessibility cache posts when VoiceOver is toggled.
    public static let notificationName = "com.apple.accessibility.cache.vot"

    typealias Read = @Sendable () async throws -> Bool
    typealias EventHandler = @Sendable (IOSDeviceChannelEvent) -> Void
    typealias Open = @Sendable (@escaping EventHandler) async throws -> any IOSDeviceChannel

    private static let logger = TrailLogger(.ios, "voiceover-observation")

    private struct State {
        var known: Bool?
        var channel: (any IOSDeviceChannel)?
        var opening: Task<Void, Never>?
        var channelToken: UInt64 = 0
        var refreshing: Task<Void, Never>?
        /// A notification or a write arrived while a read ran: that read may be stale, read again.
        var dirty = false
        var closed = false
    }

    private let device: String
    private let read: Read
    private let open: Open
    private let state = Mutex(State())
    private let signals = IOSSignalBroadcast()

    init(device: String, read: @escaping Read, open: @escaping Open) {
        self.device = device
        self.read = read
        self.open = open
    }

    // MARK: Reading

    /// VoiceOver now: cached once the channel is open, read once otherwise. `nil` when the read failed (logged,
    /// never thrown: input must not fail for a courtesy read).
    public func current() async -> Bool? {
        await watch()
        let watching = state.withLock { $0.channel != nil }
        guard watching else { return await readWithoutCache() }
        if let known = state.withLock({ $0.known }) { return known }
        await refresh(invalidate: false).value
        return state.withLock { $0.known }
    }

    /// Opens the notification channel when it is not open (first use, or after it ended). Safe to call often.
    public func watch() async {
        let task = state.withLock { state -> Task<Void, Never>? in
            guard !state.closed, state.channel == nil else { return nil }
            if let opening = state.opening { return opening }
            let task = Task { [weak self] in
                guard let self else { return }
                await self.openChannel()
            }
            state.opening = task
            return task
        }
        await task?.value
    }

    /// One signal after the answer changed (a notification, or a write that differs from what was known), and when
    /// the channel ended. Opens the channel. Finishes when the observation is closed.
    public func changes() async -> AsyncStream<Void> {
        await watch()
        return signals.subscribe()
    }

    // MARK: Writing

    /// Write-through: Trail itself switched VoiceOver, or read it, so the answer is known without another read.
    public func record(_ enabled: Bool) {
        let changed = state.withLock { state -> Bool in
            let old = state.known
            state.known = enabled
            if state.refreshing != nil { state.dirty = true }
            return old != nil && old != enabled
        }
        if changed { signals.signal() }
    }

    /// Ends the channel and every `changes()` stream. The connection's teardown calls it before the tunnel closes.
    public func close() async {
        let channel = state.withLock { state -> (any IOSDeviceChannel)? in
            state.closed = true
            defer { state.channel = nil; state.known = nil }
            return state.channel
        }
        signals.finish()
        guard let channel else { return }
        do {
            try await channel.close()
        } catch {
            Self.logger.debug(
                "VoiceOver notification channel close failed",
                ["device": .id(device), "error.type": .type(of: error), "error": .error(error)]
            )
        }
    }

    // MARK: Channel

    private func openChannel() async {
        let token = state.withLock { state -> UInt64 in
            state.channelToken += 1
            return state.channelToken
        }
        let channel: any IOSDeviceChannel
        do {
            channel = try await open { [weak self] event in self?.handle(event, token: token) }
        } catch {
            state.withLock { $0.opening = nil }
            Self.logger.debug(
                "VoiceOver notification channel could not open; reading the device on every use",
                ["device": .id(device), "error.type": .type(of: error), "error": .error(error)]
            )
            return
        }
        let kept = state.withLock { state -> Bool in
            state.opening = nil
            guard !state.closed else { return false }
            state.channel = channel
            return true
        }
        if kept {
            // What was known before the channel existed may have changed unseen: read it again. The read compares
            // with what was known and signals a change, so nothing is lost while the channel was opening.
            if state.withLock({ $0.known != nil }) { refresh(invalidate: true) }
            return
        }
        do {
            try await channel.close()
        } catch {
            Self.logger.debug(
                "VoiceOver notification channel close failed",
                ["device": .id(device), "error.type": .type(of: error), "error": .error(error)]
            )
        }
    }

    private func handle(_ event: IOSDeviceChannelEvent, token: UInt64) {
        switch event {
        case .element:
            // The notification carries no value (and only one name is subscribed): read VoiceOver once.
            refresh(invalidate: true)
        case .ended(let failure):
            let current = state.withLock { state -> Bool in
                guard state.channelToken == token, !state.closed else { return false }
                state.channel = nil
                state.known = nil
                return true
            }
            guard current else { return }
            if let failure {
                Self.logger.debug(
                    "VoiceOver notification channel ended with a failure; unknown until the next use",
                    ["device": .id(device), "error.type": .type(of: failure), "error": .error(failure)]
                )
            } else {
                Self.logger.debug(
                    "VoiceOver notification channel ended; unknown until the next use",
                    ["device": .id(device)]
                )
            }
            signals.signal()
        case .issue(let description):
            Self.logger.debug(
                "VoiceOver notification event not understood",
                ["device": .id(device), "detail": .private(description)]
            )
        }
    }

    // MARK: Reads

    /// The one read in flight, started if none. `invalidate` marks it stale-able (a notification or write
    /// arrived), so it reads again when it ends; a plain caller just joins it.
    @discardableResult
    private func refresh(invalidate: Bool) -> Task<Void, Never> {
        state.withLock { state -> Task<Void, Never> in
            if let refreshing = state.refreshing {
                if invalidate { state.dirty = true }
                return refreshing
            }
            let task = Task { [weak self] in
                guard let self else { return }
                await self.drain()
            }
            state.refreshing = task
            return task
        }
    }

    private func drain() async {
        while true {
            state.withLock { $0.dirty = false }
            let outcome: Result<Bool, any Error>
            do {
                outcome = .success(try await read())
            } catch {
                outcome = .failure(error)
                Self.logger.debug(
                    "VoiceOver state could not be read",
                    ["device": .id(device), "error.type": .type(of: error), "error": .error(error)]
                )
            }
            let (again, changed) = state.withLock { state -> (Bool, Bool) in
                if state.dirty && !state.closed { return (true, false) }
                let old = state.known
                switch outcome {
                case .success(let enabled): state.known = enabled
                // A failed read leaves nothing trustworthy: unknown, so the next use reads again.
                case .failure: state.known = nil
                }
                state.refreshing = nil
                return (false, old != nil && old != state.known)
            }
            if changed { signals.signal() }
            if !again { return }
        }
    }

    private func readWithoutCache() async -> Bool? {
        do {
            return try await read()
        } catch {
            Self.logger.debug(
                "VoiceOver state could not be read",
                ["device": .id(device), "error.type": .type(of: error), "error": .error(error)]
            )
            return nil
        }
    }
}

public extension IOSDeviceVoiceOverObservation {
    /// The observation of this connection's generation, created on first use over its device services (read
    /// `getvoiceover`, open the notification channel). Captures the services, not the connection: no cycle.
    static func attached(to connection: any IOSDeviceStateToolsConnection) -> IOSDeviceVoiceOverObservation {
        connection.attachments.value(IOSDeviceVoiceOverObservation.self) {
            let services = Result<any IOSDeviceServices, any Error>(catching: { try connection.deviceServices() })
            return IOSDeviceVoiceOverObservation(
                device: connection.udid,
                read: { try await IOSDeviceConfigurationActions.voiceOverEnabled(try services.get()) },
                open: { events in
                    try await services.get()
                        .openNotifications([IOSDeviceVoiceOverObservation.notificationName], events: events)
                }
            )
        }
    }
}
