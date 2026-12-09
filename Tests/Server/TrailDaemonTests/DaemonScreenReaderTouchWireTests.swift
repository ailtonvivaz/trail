import Foundation
import Testing
import TrailAPITypes
import TrailRuntime
@testable import TrailDaemon

@Suite("Daemon screen reader state wire: touchReachesReader")
struct DaemonScreenReaderTouchWireTests {
    @Test("the field maps through and survives JSON; nil stays absent")
    func fieldRoundTripsAndStaysAbsentWhenNil() throws {
        let bypassed = DaemonWireMapper.screenReaderState(
            ScreenReaderState(enabled: true, reader: .voiceOver, touchReachesReader: false)
        )
        #expect(bypassed.touchReachesReader == false)
        let data = try JSONEncoder().encode(bypassed)
        let decoded = try JSONDecoder().decode(Components.Schemas.ScreenReaderState.self, from: data)
        #expect(decoded.touchReachesReader == false)
        #expect(decoded.enabled)

        let plain = DaemonWireMapper.screenReaderState(ScreenReaderState(enabled: true, reader: .voiceOver))
        #expect(plain.touchReachesReader == nil)
        let object = try #require(
            JSONSerialization.jsonObject(with: try JSONEncoder().encode(plain)) as? [String: Any]
        )
        #expect(object["touchReachesReader"] == nil)
    }
}
