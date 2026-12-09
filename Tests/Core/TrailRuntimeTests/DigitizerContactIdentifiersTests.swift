import Testing
@testable import TrailRuntime

@Suite("Digitizer contact identifiers")
struct DigitizerContactIdentifiersTests {
    @Test("a finger keeps its identifier while down and frees it on the frame it lifts")
    func keptWhileDown() {
        var identifiers = DigitizerContactIdentifiers()
        let first = identifiers.identifier(finger: 0, touching: true)
        #expect(identifiers.identifier(finger: 0, touching: true) == first)
        #expect(identifiers.identifier(finger: 0, touching: false) == first)
    }

    @Test("a finger that lifts and lands again at once, with the same finger id, gets a new identifier")
    func liftAndLandAgain() {
        var identifiers = DigitizerContactIdentifiers()
        let down = (0 ..< 5).map { identifiers.identifier(finger: $0, touching: true) }
        #expect(Set(down).count == 5)
        let lifted = identifiers.identifier(finger: 3, touching: false)
        let landed = identifiers.identifier(finger: 3, touching: true)
        #expect(landed != lifted)
        #expect(!down.contains(landed))
    }

    @Test("identifiers go round 1...30, never one a finger down holds")
    func wrapsAroundSkippingHeld() {
        var identifiers = DigitizerContactIdentifiers()
        let held = identifiers.identifier(finger: 9, touching: true)
        var seen: [UInt8] = []
        for _ in 0 ..< 40 {
            let identifier = identifiers.identifier(finger: 0, touching: true)
            seen.append(identifier)
            _ = identifiers.identifier(finger: 0, touching: false)
        }
        #expect(seen.allSatisfy { DigitizerContactIdentifiers.range.contains($0) })
        #expect(!seen.contains(held))
        #expect(seen.first == held + 1)
    }

    @Test("a new gesture after releaseAll goes on from where the rotation was")
    func releaseAllKeepsRotation() {
        var identifiers = DigitizerContactIdentifiers()
        let first = identifiers.identifier(finger: 0, touching: true)
        identifiers.releaseAll()
        #expect(identifiers.identifier(finger: 0, touching: true) != first)
    }
}
