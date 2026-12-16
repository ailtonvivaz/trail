import Testing
@testable import TrailRuntime

@Suite("Digitizer contact identifiers")
struct DigitizerContactIdentifiersTests {
    private let start = ContinuousClock.now

    private func after(_ milliseconds: Int) -> ContinuousClock.Instant {
        start + .milliseconds(milliseconds)
    }

    @Test("a finger keeps its identifier while down and on the frame it lifts")
    func keptWhileDown() {
        var identifiers = DigitizerContactIdentifiers()
        let frames = [(true, 0), (true, 500), (false, 1_000)].map { touching, ms in
            identifiers.identifier(finger: 0, touching: touching, at: after(ms))
        }
        #expect(frames == [1, 1, 1])
    }

    @Test("a landing 100 ms after the lift gets the same identifier; a sooner one gets the next", arguments: [
        (0, 2), (20, 2), (99, 2), (100, 1), (5_000, 1),
    ] as [(Int, UInt8)])
    func restAfterLift(sinceLift: Int, expected: UInt8) {
        var identifiers = DigitizerContactIdentifiers()
        _ = identifiers.identifier(finger: 0, touching: true, at: after(0))
        _ = identifiers.identifier(finger: 0, touching: false, at: after(50))
        #expect(identifiers.identifier(finger: 0, touching: true, at: after(50 + sinceLift)) == expected)
    }

    @Test("a long session of clicks stays on the first identifier")
    func clicksStayLow() {
        // VoiceOver ignores identifiers above 18: a click that got one opened the app instead of
        // focusing it.
        var identifiers = DigitizerContactIdentifiers()
        let landings = (0 ..< 40).map { click in
            let identifier = identifiers.identifier(finger: 0, touching: true, at: after(click * 200))
            _ = identifiers.identifier(finger: 0, touching: false, at: after(click * 200 + 60))
            return identifier
        }
        #expect(landings == Array(repeating: 1, count: 40))
    }

    @Test("five fingers that lift and five that land at once never share an identifier")
    func fiveLiftedFiveLanding() {
        var identifiers = DigitizerContactIdentifiers()
        let down = (0 ..< 5).map { identifiers.identifier(finger: $0, touching: true, at: after(0)) }
        let lifted = (0 ..< 5).map { identifiers.identifier(finger: $0, touching: false, at: after(60)) }
        let landed = (0 ..< 5).map { identifiers.identifier(finger: $0, touching: true, at: after(60)) }
        #expect(down == [1, 2, 3, 4, 5])
        #expect(lifted == down)
        #expect(landed == [6, 7, 8, 9, 10])
    }

    @Test("with no rested identifier left, a landing takes the one lifted longest ago")
    func longestAgoWhenNoneRested() {
        var identifiers = DigitizerContactIdentifiers()
        for tap in 0 ..< 10 {
            _ = identifiers.identifier(finger: 0, touching: true, at: after(tap * 2))
            _ = identifiers.identifier(finger: 0, touching: false, at: after(tap * 2 + 1))
        }
        #expect(identifiers.identifier(finger: 0, touching: true, at: after(20)) == 1)
        #expect(identifiers.identifier(finger: 1, touching: true, at: after(20)) == 2)
    }

    @Test("releaseAll counts every finger down as lifted at that moment")
    func releaseAllRests() {
        var identifiers = DigitizerContactIdentifiers()
        _ = identifiers.identifier(finger: 0, touching: true, at: after(0))
        identifiers.releaseAll(at: after(500))
        var later = identifiers
        #expect(identifiers.identifier(finger: 0, touching: true, at: after(520)) == 2)
        #expect(later.identifier(finger: 0, touching: true, at: after(600)) == 1)
    }
}
