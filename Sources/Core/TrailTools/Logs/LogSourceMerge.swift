import Foundation

/// Puts a React Native app's JavaScript entries next to the platform's.
///
/// Trail never invents chronology: two lists are interleaved by time only when every entry in
/// both carries a full date (iOS `log show` does; Android `logcat` omits the year and the guest
/// time zone). Otherwise the JavaScript entries follow the system ones, each list in its order.
public enum LogSourceMerge {
    /// The timestamp written on JavaScript entries: the same shape `log show` uses, so every
    /// surface reads both sources alike.
    public static func timestamp(_ date: Date) -> String {
        formatter.string(from: date)
    }

    /// A full date, or nil when the timestamp lacks a year or a zone.
    public static func date(_ timestamp: String?) -> Date? {
        guard let timestamp else { return nil }
        for parser in parsers {
            if let date = parser.date(from: timestamp) { return date }
        }
        return nil
    }

    public static func merge(system: [LogEntry], javascript: [LogEntry]) -> [LogEntry] {
        guard !system.isEmpty else { return javascript }
        guard !javascript.isEmpty else { return system }
        let systemDates = system.map { date($0.sourceTimestamp) }
        let javascriptDates = javascript.map { date($0.sourceTimestamp) }
        guard !systemDates.contains(nil), !javascriptDates.contains(nil) else { return system + javascript }

        var merged: [LogEntry] = []
        merged.reserveCapacity(system.count + javascript.count)
        var left = 0
        var right = 0
        while left < system.count, right < javascript.count {
            // Ties keep the system entry first; each list's own order is never changed.
            if javascriptDates[right]! < systemDates[left]! {
                merged.append(javascript[right])
                right += 1
            } else {
                merged.append(system[left])
                left += 1
            }
        }
        merged.append(contentsOf: system[left...])
        merged.append(contentsOf: javascript[right...])
        return merged
    }

    /// One live stream out of several, in arrival order. The first subscription is the one the
    /// read depends on: when it fails or ends, so does the merged stream. The others are best
    /// effort and end quietly (a React Native app can go away while the device keeps logging).
    public static func follow(
        primary: LogFollowProviderSubscription,
        secondary: [LogFollowProviderSubscription]
    ) -> LogFollowProviderSubscription {
        let (stream, continuation) = AsyncThrowingStream<LogFollowProviderEvent, any Error>.makeStream(
            bufferingPolicy: .bufferingNewest(LogFollowLimits.maximumBufferedEvents)
        )
        let primaryPump = Task {
            do {
                for try await event in primary.events { continuation.yield(event) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        let secondaryPumps = secondary.map { subscription in
            Task {
                do {
                    for try await event in subscription.events { continuation.yield(event) }
                } catch {
                    ReactNativeLog.inspector.debug(
                        "A secondary log source ended: \(error: error)"
                    )
                }
            }
        }
        let all = [primary] + secondary
        return LogFollowProviderSubscription(events: stream) {
            primaryPump.cancel()
            for pump in secondaryPumps { pump.cancel() }
            for subscription in all { await subscription.close() }
            continuation.finish()
        }
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"
        return formatter
    }()

    private static let parsers: [DateFormatter] = ["yyyy-MM-dd HH:mm:ss.SSSSSSZ", "yyyy-MM-dd HH:mm:ss.SSSZ", "yyyy-MM-dd HH:mm:ssZ"]
        .map { format in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            return formatter
        }
}
