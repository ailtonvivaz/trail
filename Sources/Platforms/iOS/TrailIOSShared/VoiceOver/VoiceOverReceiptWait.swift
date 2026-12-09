import Foundation
import TrailLogging

/// How a command receipt waits for what VoiceOver says, the same on the physical iPhone and the iOS Simulator.
public enum VoiceOverReceiptWait {
    private enum Event: Sendable {
        case signal
        case streamEnded
        case timer(Int)
    }

    private static let logger = TrailLogger(.ios, "voiceover-receipt")

    /// The phrases after `since`, once VoiceOver has been quiet for `quiet` (at most `wait`). Woken by the journal's
    /// `signals` (subscribe BEFORE sending the input, so a signal it causes is never missed) and by one timer for the
    /// next deadline; nothing wakes on a fixed interval.
    public static func awaitSpeech(
        since: UInt64,
        wait: Duration,
        quiet: Duration,
        reader: any VoiceOverSpeechReading,
        signals: AsyncStream<Void>
    ) async throws -> [VoiceOverPhrase] {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: wait)
        let (events, continuation) = AsyncStream<Event>.makeStream()
        let pump = Task {
            for await _ in signals { continuation.yield(.signal) }
            continuation.yield(.streamEnded)
        }
        var timer: Task<Void, Never>?
        defer {
            pump.cancel()
            timer?.cancel()
            continuation.finish()
        }
        var iterator = events.makeAsyncIterator()
        var phrases = await reader.speech(since: since).phrases
        var lastChange = clock.now
        var generation = 0
        loop: while true {
            let now = clock.now
            if now >= deadline { break }
            var wakeAt = deadline
            if !phrases.isEmpty {
                let quietAt = lastChange.advanced(by: quiet)
                if now >= quietAt { break }
                wakeAt = min(deadline, quietAt)
            }
            generation += 1
            let id = generation
            timer?.cancel()
            timer = Task {
                do {
                    try await clock.sleep(until: wakeAt)
                } catch {
                    logger.debug("VoiceOver receipt timer cancelled", ["error.type": .type(of: error)])
                    return
                }
                continuation.yield(.timer(id))
            }
            guard let event = await iterator.next() else { break }
            switch event {
            case .signal:
                let latest = await reader.speech(since: since).phrases
                if latest.count != phrases.count { lastChange = clock.now }
                phrases = latest
            case .streamEnded:
                break loop
            case .timer:
                continue loop
            }
        }
        try Task.checkCancellation()
        return await reader.speech(since: since).phrases
    }
}
