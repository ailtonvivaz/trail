/// Gives each finger of a live gesture the contact identifier a multi-touch digitizer report carries
/// (`1...30`), new for every finger that lands and kept while it is down.
///
/// A stream finger id is reused as soon as a finger lifts (the lowest free slot), and a person's
/// finger can lift and land again within 20 ms. Sent as the same contact identifier, the guest took
/// the lift and the new landing as one contact that never lifted: the finger stayed down in the app
/// with nothing on the screen (iOS Simulator). Identifiers here go round the
/// whole range, so a lifted finger's identifier comes back only after every other one was used.
public struct DigitizerContactIdentifiers: Sendable, Equatable {
    /// The identifiers the guest accepts (above 30 it dropped the contact).
    public static let range: ClosedRange<UInt8> = 1 ... 30

    private var assigned: [UInt8: UInt8] = [:]
    private var next: UInt8 = range.lowerBound

    public init() {}

    /// The contact identifier of `finger` in this frame. A finger that lands gets the next identifier
    /// no finger down uses; one that lifts keeps its identifier for this frame and frees it after.
    public mutating func identifier(finger: UInt8, touching: Bool) -> UInt8 {
        if let identifier = assigned[finger] {
            if !touching { assigned[finger] = nil }
            return identifier
        }
        let inUse = Set(assigned.values)
        var candidate = next
        while inUse.contains(candidate) { candidate = Self.after(candidate) }
        next = Self.after(candidate)
        if touching { assigned[finger] = candidate }
        return candidate
    }

    /// Forgets every finger (the gesture ended or was cut short); the rotation goes on.
    public mutating func releaseAll() {
        assigned.removeAll()
    }

    private static func after(_ identifier: UInt8) -> UInt8 {
        identifier >= range.upperBound ? range.lowerBound : identifier + 1
    }
}
