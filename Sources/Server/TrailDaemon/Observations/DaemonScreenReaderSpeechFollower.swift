import Foundation
import Synchronization
import TrailLogging
import TrailRuntime
import TrailTools

/// Follows one device's screen reader speech for the observation topics that need it
/// (`screenReaderSpeech`, and the `screenReaderCursor` signal): one reader of the device's speech
/// journal, shared by every listener and alive only while somebody listens.
///
/// The journal is read from its last mark when the platform says it grew (`signals`: the Android
/// Runner's `runner.screen-reader.changed` push, the VoiceOver helper's speech event), never on a
/// timer. A source that cannot open or ends is opened again with a backoff, sooner on `recoveries`
/// (the reader turned on); `safetyInterval` is the net while it is down. The loop is the topics'
/// own `SignaledObservationSource`, so a burst of signals is one read.
actor DaemonScreenReaderSpeechFollower {
    typealias Read = @Sendable (DeviceID, ScreenReaderSpeechMark?) async throws -> ScreenReaderSpeechResult
    typealias Signals = @Sendable (DeviceID) async throws -> AsyncStream<Void>
    typealias Recoveries = @Sendable (DeviceID) -> AsyncStream<Void>
    typealias Sleep = @Sendable (Duration) async throws -> Void

    private struct Follow {
        let task: Task<Void, Never>
        var listeners: [UInt64: AsyncStream<[ScreenReaderUtterance]>.Continuation]
    }

    fileprivate static let logger = TrailLogger(.daemon, "screen-reader-speech")

    private let safetyInterval: Duration
    private let debounce: Duration
    private let signalRetry: SignaledObservationRetry
    private let sleep: Sleep
    private let signals: Signals
    private let recoveries: Recoveries
    private let read: Read
    private var follows: [DeviceID: Follow] = [:]
    private var nextListenerID: UInt64 = 0

    init(
        safetyInterval: Duration = .seconds(30),
        debounce: Duration = .milliseconds(50),
        signalRetry: SignaledObservationRetry = .init(),
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        signals: @escaping Signals,
        recoveries: @escaping Recoveries = { _ in AsyncStream { $0.finish() } },
        read: @escaping Read
    ) {
        self.safetyInterval = safetyInterval
        self.debounce = debounce
        self.signalRetry = signalRetry
        self.sleep = sleep
        self.signals = signals
        self.recoveries = recoveries
        self.read = read
    }

    /// What the reader says on `deviceID` from now on, one batch per journal read that found
    /// speech, in mark order. Phrases said before the call are not delivered: they belong to before
    /// the listener came. The stream ends only when its consumer stops (or drops it).
    func utterances(deviceID: DeviceID) -> AsyncStream<[ScreenReaderUtterance]> {
        nextListenerID += 1
        let id = nextListenerID
        let (stream, continuation) = AsyncStream<[ScreenReaderUtterance]>.makeStream()
        continuation.onTermination = { @Sendable _ in
            Task { await self.removeListener(id, deviceID: deviceID) }
        }
        if var follow = follows[deviceID] {
            follow.listeners[id] = continuation
            follows[deviceID] = follow
        } else {
            follows[deviceID] = Follow(task: startFollowing(deviceID), listeners: [id: continuation])
            Self.logger.debug("Screen reader speech follow started", ["deviceId": .id(deviceID.rawValue)])
        }
        return stream
    }

    /// For diagnostics and tests: the devices whose journal is being read.
    var followedDevices: Set<DeviceID> { Set(follows.keys) }

    private func removeListener(_ id: UInt64, deviceID: DeviceID) {
        guard var follow = follows[deviceID], follow.listeners.removeValue(forKey: id) != nil else { return }
        if follow.listeners.isEmpty {
            follow.task.cancel()
            follows[deviceID] = nil
            Self.logger.debug("Screen reader speech follow stopped", ["deviceId": .id(deviceID.rawValue)])
        } else {
            follows[deviceID] = follow
        }
    }

    fileprivate func deliver(_ utterances: [ScreenReaderUtterance], deviceID: DeviceID) {
        guard let follow = follows[deviceID] else { return }
        for continuation in follow.listeners.values { continuation.yield(utterances) }
    }

    private func startFollowing(_ deviceID: DeviceID) -> Task<Void, Never> {
        let reader = SpeechJournalReader(deviceID: deviceID, read: read) { [weak self] utterances in
            await self?.deliver(utterances, deviceID: deviceID)
        }
        let signals = signals
        let recoveries = recoveries
        let source = SignaledObservationSource<SpeechJournalReader.Reading>(
            name: "screenReaderSpeech",
            safetyInterval: safetyInterval,
            debounce: debounce,
            signalRetry: signalRetry,
            sleep: sleep,
            signals: { try await signals(deviceID) },
            recoveries: { recoveries(deviceID) },
            needsRecovery: { $0 == .failed },
            read: { try await reader.next() }
        )
        return Task {
            do {
                // The reader delivers what it finds itself (the source keeps only the newest
                // reading, which must never drop a batch); the values only mark progress.
                for try await _ in source.values() {}
            } catch {
                Self.logger.debug(
                    "Screen reader speech follow ended",
                    ["deviceId": .id(deviceID.rawValue), "error.type": .type(of: error)]
                )
            }
        }
    }
}

/// The journal of one device read from its last mark, delivering every new phrase.
private final class SpeechJournalReader: Sendable {
    /// What one read found, for the source's change check: the mark moved, or the read failed.
    enum Reading: Sendable, Equatable {
        case at(ScreenReaderSpeechMark)
        case failed
    }

    private struct State {
        /// nil until the first read: that read only finds where "now" is in the journal.
        var mark: ScreenReaderSpeechMark?
        var failing = false
    }

    private let deviceID: DeviceID
    private let read: DaemonScreenReaderSpeechFollower.Read
    private let deliver: @Sendable ([ScreenReaderUtterance]) async -> Void
    private let state = Mutex(State())

    init(
        deviceID: DeviceID,
        read: @escaping DaemonScreenReaderSpeechFollower.Read,
        deliver: @escaping @Sendable ([ScreenReaderUtterance]) async -> Void
    ) {
        self.deviceID = deviceID
        self.read = read
        self.deliver = deliver
    }

    /// Reads once (the source never overlaps its reads); a failure is a reading, not an error, so
    /// the follow goes on and the source's recovery and safety read bring it back.
    func next() async throws -> Reading {
        let mark = state.withLock { $0.mark }
        var speech: ScreenReaderSpeechResult
        do {
            speech = try await read(deviceID, mark)
            // A journal that started over has nothing past the old mark: what it holds already is read
            // from its beginning.
            if let mark, speech.next < mark, speech.next.value > 0, speech.utterances.isEmpty {
                speech = try await read(deviceID, nil)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let first = state.withLock { state -> Bool in
                defer { state.failing = true }
                return !state.failing
            }
            if first {
                DaemonScreenReaderSpeechFollower.logger.debug(
                    "Screen reader speech read failed; reading again on the next signal or recovery",
                    ["deviceId": .id(deviceID.rawValue), "error.type": .type(of: error)]
                )
            }
            return .failed
        }
        if let previous = mark, speech.next < previous {
            // The journal started over (helper or Runner restarted): its marks are new. What this
            // read returned is from the new journal, said after the listener came.
            DaemonScreenReaderSpeechFollower.logger.debug(
                "Screen reader speech journal restarted",
                ["deviceId": .id(deviceID.rawValue)]
            )
        }
        if mark != nil, !speech.utterances.isEmpty {
            await deliver(speech.utterances)
        }
        let recovered = state.withLock { state -> Bool in
            state.mark = speech.next
            defer { state.failing = false }
            return state.failing
        }
        if recovered {
            DaemonScreenReaderSpeechFollower.logger.debug("Screen reader speech read back", ["deviceId": .id(deviceID.rawValue)])
        }
        return .at(speech.next)
    }
}
