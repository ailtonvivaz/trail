import CoreGraphics
import Foundation
import Testing
import TrailIOSShared
import TrailRuntime
import TrailTools

@testable import TrailIOSSimulatorTools

/// VoiceOver on the iOS Simulator: which path each command takes and how the cursor finds
/// its element in the tree.
@Suite("iOS screen reader provider")
struct IOSSimulatorScreenReaderToolProviderTests {
    @Test("Every command of the family has a path; activate is the element's press")
    func paths() {
        #expect(IOSSimulatorToolsProvider.voiceOverPath(for: .next) == .readerCommand("MoveToNextElement"))
        #expect(IOSSimulatorToolsProvider.voiceOverPath(for: .activate) == .cursorAction(.press))
        // VoiceOver's own long press reaches the app; AXElement longPress did not (seen in the sample app).
        #expect(IOSSimulatorToolsProvider.voiceOverPath(for: .longPress) == .readerCommand("PerformLongPress"))
        #expect(IOSSimulatorToolsProvider.voiceOverPath(for: .rotorDown) == .readerCommand("NextRotorItem"))
        #expect(Set(IOSSimulatorToolsProvider.voiceOverCommandNames).count == ScreenReaderCommand.allCases.count - 1)
    }

    @Test("Every command and the announcements are announced; the stream is not yet")
    func availability() {
        let availability = IOSSimulatorToolsProvider.screenReaderAvailability()
        let ready = Set(availability.operations.filter { $0.status == .ready }.map(\.id))
        for command in ScreenReaderCommand.allCases {
            #expect(ready.contains(ScreenReaderOperation.command(command)))
        }
        #expect(!ready.contains(ScreenReaderOperation.speechStream))
        #expect(ready.contains(ScreenReaderOperation.announcementsRead))
    }

    @Test("VoiceOver's rate is the percent of its slider, 50 the default; out-of-range values fail before running")
    func speechRate() throws {
        let rate = IOSSimulatorToolsProvider.speechRate(fromVoiceOver: 0.5)
        #expect(rate.value == 50)
        #expect(rate.scale == .percent)
        #expect(rate.minimum == 0 && rate.maximum == 100 && rate.defaultValue == 50)
        #expect(IOSSimulatorToolsProvider.speechRate(fromVoiceOver: 0.734).value == 73)
        try rate.validate(100)
        #expect(throws: TrailError.self) { try rate.validate(101) }
        #expect(throws: TrailError.self) { try rate.validate(.nan) }
    }

    @Test("Phrases map to utterances with the request as group and the origin, full text, no cut")
    func utterances() {
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        let long = String(repeating: "word ", count: 40)
        let utterances = IOSSimulatorToolsProvider.utterances([
            VoiceOverPhrase(text: long, time: time, mark: 1, request: 1, origin: .element),
            VoiceOverPhrase(text: "Saved", time: time, mark: 2, request: 2, origin: .announcement),
            VoiceOverPhrase(text: "Scroll", time: time, mark: 3, request: 3, origin: .system),
        ])
        #expect(utterances == [
            ScreenReaderUtterance(text: long, timestamp: time, mark: ScreenReaderSpeechMark(1), group: "r1", origin: .element),
            ScreenReaderUtterance(text: "Saved", timestamp: time, mark: ScreenReaderSpeechMark(2), group: "r2", origin: .announcement),
            ScreenReaderUtterance(text: "Scroll", timestamp: time, mark: ScreenReaderSpeechMark(3), group: "r3", origin: .system),
        ])
    }

    @Test("An announcement maps without application id; the simulator's log has a pid, not a bundle id")
    func announcementMapping() {
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        let announcement = VoiceOverAnnouncement(text: "Saved", time: time, mark: 4, pid: 812, processName: nil)
        #expect(announcement.applicationAnnouncement == ApplicationAnnouncement(
            text: "Saved", kind: .announcement, priority: nil, applicationID: nil,
            timestamp: time, mark: ScreenReaderSpeechMark(4)
        ))
    }
}
