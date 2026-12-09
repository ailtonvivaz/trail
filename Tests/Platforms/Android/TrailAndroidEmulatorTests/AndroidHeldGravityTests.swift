import Testing
import TrailRuntime

@testable import TrailAndroidEmulator

@Suite("Android held gravity")
struct AndroidHeldGravityTests {
    @Test("Each held orientation sets the accelerometer the guest turns by")
    func sensorValues() throws {
        #expect(try AndroidHeldGravity(.portrait).acceleration == [0, 9.81, 0])
        #expect(try AndroidHeldGravity(.landscapeLeft).acceleration == [9.81, 0, 0])
        #expect(try AndroidHeldGravity(.landscapeRight).acceleration == [-9.81, 0, 0])
        #expect(try AndroidHeldGravity(.portraitUpsideDown).acceleration == [0, -9.81, 0])
        #expect(throws: TrailError.self) { try AndroidHeldGravity(.faceUp) }
    }

    @Test("A shake swings across the held axis and a flat reading shakes upright")
    func shakeSamples() throws {
        #expect(AndroidHeldGravity.upright.shakeSamples == [[12, 9.81, 0], [-12, 9.81, 0], [12, 9.81, 0], [-12, 9.81, 0]])
        #expect(try AndroidHeldGravity(.landscapeLeft).shakeSamples == [[9.81, 12, 0], [9.81, -12, 0], [9.81, 12, 0], [9.81, -12, 0]])
        #expect(AndroidHeldGravity(reported: .faceUp) == .upright)
        #expect(AndroidHeldGravity(reported: nil) == .upright)
    }
}
