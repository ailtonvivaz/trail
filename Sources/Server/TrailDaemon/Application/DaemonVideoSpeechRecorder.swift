import Foundation
import TrailLogging
import TrailRuntime
import TrailTools

/// Keeps what the device's screen reader says during a video on the video's timeline: one
/// `speech` event per phrase, at the time the voice began it, with when it stopped and whether it
/// was cut short, as the device tells.
///
/// A phrase reaches the follower as soon as the reader asks to say it; its timing comes later.
/// So each phrase waits here until the device settles it (the voice stopped it, or dropped it
/// before it began) and only then is written, once. A device that tells no timing at all has
/// its phrases written when the next piece of feedback comes, at the time the reader asked; a
/// phrase the device dropped before saying it is never written.
///
/// What the device says is read again from the oldest waiting phrase on every batch, so the
/// timing arrives even when the follower only reports new phrases.
///
/// The video may outlive the device's connection: the journal then starts over in the next Session,
/// with marks from the beginning, and the recording goes on from there.
actor DaemonVideoSpeechRecorder {
    typealias Read = @Sendable (ScreenReaderSpeechMark?) async throws -> ScreenReaderSpeechResult
    typealias Write = @Sendable (ScreenVideoEvent) -> Void

    private static let logger = TrailLogger(.daemon, "captures")
    /// How many phrases may wait for their timing; past it the oldest is written as it stands.
    static let waitingLimit = 128

    private let zero: Date
    private let read: Read
    private let write: Write
    private var waiting: [ScreenReaderUtterance] = []
    /// The highest mark taken; the phrases after it are the ones the follower has not delivered yet.
    private var highest: ScreenReaderSpeechMark?
    /// True once any phrase came with timing: the device tells, so phrases wait for it.
    private var deviceTellsTiming = false
    private var relay: Task<Void, Never>?
    private var finished = false
    /// How many phrases went on the timeline.
    private var recorded = 0

    /// `zero` is the wall-clock time of the video's first instant; `write` appends to its timeline.
    init(zero: Date, read: @escaping Read, write: @escaping Write) {
        self.zero = zero
        self.read = read
        self.write = write
    }

    /// Follows `batches` (the speech follower's: only what is said from now on) until `finish`.
    /// False when it already finished (the video stopped first) or already follows.
    @discardableResult
    func start(_ batches: AsyncStream<[ScreenReaderUtterance]>) -> Bool {
        guard !finished, relay == nil else { return false }
        relay = Task { [weak self] in
            for await batch in batches {
                guard let self else { return }
                await self.take(batch)
            }
        }
        return true
    }

    /// Takes new phrases and writes those the device has settled.
    func take(_ batch: [ScreenReaderUtterance]) async {
        for utterance in batch {
            // The follower delivers each phrase once, in mark order: a mark already passed is a new
            // journal's. The one before it has no more timing to tell.
            if let highest, utterance.mark <= highest {
                for lost in waiting { record(lost) }
                waiting.removeAll()
            }
            waiting.append(utterance)
            highest = utterance.mark
        }
        await refresh()
        writeSettled(final: false)
    }

    /// Stops following, reads the timing once more and writes every phrase still waiting. Returns how
    /// many phrases went on the timeline. `deviceAway`: the device's connection is gone and is not read,
    /// so closing the video never waits for it.
    @discardableResult
    func finish(deviceAway: Bool = false) async -> Int {
        finished = true
        relay?.cancel()
        relay = nil
        guard !deviceAway else {
            writeSettled(final: true)
            return recorded
        }
        // What the reader said just before the stop, not delivered yet.
        if let highest {
            do {
                let trailing = try await read(highest).utterances.filter { $0.mark > highest }
                waiting.append(contentsOf: trailing)
            } catch {
                Self.logger.debug(
                    "Screen reader speech at the video's end not read",
                    ["error.type": .type(of: error)]
                )
            }
        }
        await refresh()
        writeSettled(final: true)
        return recorded
    }

    /// Reads the waiting phrases again, for the timing that came after them.
    private func refresh() async {
        guard let oldest = waiting.map(\.mark).min() else { return }
        let since = oldest.value > 0 ? ScreenReaderSpeechMark(oldest.value - 1) : nil
        let fresh: ScreenReaderSpeechResult
        do {
            fresh = try await read(since)
        } catch is CancellationError {
            return
        } catch {
            Self.logger.debug(
                "Screen reader speech not read again for the video; writing it as it stands",
                ["error.type": .type(of: error)]
            )
            return
        }
        let byMark = Dictionary(fresh.utterances.map { ($0.mark, $0) }, uniquingKeysWith: { _, last in last })
        waiting = waiting.map { utterance in
            // A journal that started over reuses marks for other phrases: keep what was seen.
            guard let update = byMark[utterance.mark], update.text == utterance.text else { return utterance }
            return update
        }
        waiting.sort { $0.mark < $1.mark }
    }

    private func writeSettled(final: Bool) {
        if waiting.contains(where: { $0.startedAt != nil || $0.endedAt != nil }) { deviceTellsTiming = true }
        var kept: [ScreenReaderUtterance] = []
        for (index, utterance) in waiting.enumerated() {
            let later = waiting[(index + 1)...]
            let settled: Bool = if final || utterance.isSettled {
                true
            } else if deviceTellsTiming {
                false
            } else {
                // No timing from this device: the next piece of feedback ends this one.
                later.contains { $0.group == nil || $0.group != utterance.group }
            }
            if settled {
                record(utterance)
            } else {
                kept.append(utterance)
            }
        }
        while kept.count > Self.waitingLimit {
            record(kept.removeFirst())
        }
        waiting = kept
    }

    private func record(_ utterance: ScreenReaderUtterance) {
        // Dropped before the voice began it: never said.
        if deviceTellsTiming, utterance.startedAt == nil, utterance.interrupted == true { return }
        let start = offset(utterance.startedAt ?? utterance.timestamp)
        recorded += 1
        write(ScreenVideoEvent(
            t: start,
            kind: .speech,
            speech: ScreenVideoSpeech(
                text: utterance.text,
                endT: utterance.endedAt.map { max(start, offset($0)) },
                interrupted: utterance.interrupted,
                group: utterance.group,
                origin: utterance.origin.map(Self.origin)
            )
        ))
    }

    /// Nanoseconds from the video's start, kept to the microsecond: the devices time speech no finer,
    /// and a `Date` carries a little rounding below that.
    private func offset(_ date: Date) -> UInt64 {
        let seconds = date.timeIntervalSince(zero)
        return seconds > 0 ? UInt64((seconds * 1_000_000).rounded()) * 1000 : 0
    }

    private static func origin(_ origin: ScreenReaderUtteranceOrigin) -> ScreenVideoSpeech.Origin {
        switch origin {
        case .element: .element
        case .announcement: .announcement
        case .system: .system
        }
    }
}
