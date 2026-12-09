import Testing
import TrailTools
@testable import TrailDaemon

@Suite("Daemon screen reader cursor wire")
struct DaemonScreenReaderCursorWireTests {
    @Test("the rotor option VoiceOver reports crosses the wire; absent stays absent")
    func rotorOption() {
        let voiceOver = DaemonWireMapper.screenReaderCursor(
            ScreenReaderCursor(elementID: "e5", label: "Olá, viajante!", rotor: "Headings")
        )
        #expect(voiceOver.rotor == "Headings")
        #expect(voiceOver.elementId == "e5")
        let talkBack = DaemonWireMapper.screenReaderCursor(ScreenReaderCursor(elementID: "e7"))
        #expect(talkBack.rotor == nil)
    }
}
