/// Gives each finger of a live gesture the contact identifier a multi-touch digitizer report carries,
/// kept while the finger is down.
///
/// A landing takes the lowest identifier that no finger down holds and that lifted at least `rest`
/// ago: one finger stays on 1, or takes 2 when it lands again at once. A person's finger can lift and
/// land within 20 ms, and with the same identifier the guest took both as one contact that never
/// lifted: the finger stayed down in the app with nothing on the screen (iOS Simulator). A landing
/// never waits for an identifier; it takes the next one.
public struct DigitizerContactIdentifiers: Sendable, Equatable {
    /// Ten are enough for five fingers down and five that just lifted. Low on purpose: VoiceOver
    /// ignores a contact above 18 (measured on the iOS 27.2 simulator), so the touch goes straight to
    /// the app, which opens what it should only focus.
    public static let range: ClosedRange<UInt8> = 1 ... 10
    /// How long a lifted identifier stays out of use; the joined contact was seen at about 20 ms.
    public static let rest: Duration = .milliseconds(100)

    private var assigned: [UInt8: UInt8] = [:]
    private var liftedAt: [UInt8: ContinuousClock.Instant] = [:]

    public init() {}

    /// The contact identifier of `finger` in the frame sent at `now`. One that lifts keeps its
    /// identifier for this frame and frees it after.
    public mutating func identifier(
        finger: UInt8,
        touching: Bool,
        at now: ContinuousClock.Instant
    ) -> UInt8 {
        let identifier = assigned[finger] ?? available(at: now)
        if touching {
            assigned[finger] = identifier
        } else {
            assigned[finger] = nil
            liftedAt[identifier] = now
        }
        return identifier
    }

    /// Forgets every finger (the gesture ended or was cut short); their identifiers count as lifted at
    /// `now`.
    public mutating func releaseAll(at now: ContinuousClock.Instant) {
        for identifier in assigned.values { liftedAt[identifier] = now }
        assigned.removeAll()
    }

    /// The lowest identifier free and rested at `now`; when every free one lifted too recently, the one
    /// that lifted longest ago.
    private func available(at now: ContinuousClock.Instant) -> UInt8 {
        let inUse = Set(assigned.values)
        let free = Self.range.filter { !inUse.contains($0) }
        let rested = free.first { identifier in
            liftedAt[identifier].map { now - $0 >= Self.rest } ?? true
        }
        // A report carries at most five contacts, so some identifier is always free.
        return rested ?? free.min { liftedAt[$0] ?? now < liftedAt[$1] ?? now } ?? Self.range.upperBound
    }
}
