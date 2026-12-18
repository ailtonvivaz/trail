import CoreGraphics
import Foundation
import Testing
@testable import TrailIOSShared

@Suite("VoiceOverLogLine")
struct VoiceOverLogLineTests {
    private typealias Line = VoiceOverLogLine

    @Test("iOS 26 speech keeps Portuguese parts and drops the empty Action")
    func ios26Speech() {
        let message = "SEND req:[0xccb6fd380] OutputRequest:\nAction: 'selecionado'\nAction: 'Permissions'\nAction: 'Tabulação'\nAction: '2 de 4'\nAction: ''"
        #expect(Line.parse(message) == .speech(parts: ["selecionado", "Permissions", "Tabulação", "2 de 4"]))
    }

    @Test("iOS 27 speech")
    func ios27Speech() {
        let message = "SEND req:[0x7c6d113c60] OutputRequest:\nAction: 'Sound'\nAction: 'Heading'"
        #expect(Line.parse(message) == .speech(parts: ["Sound", "Heading"]))
    }

    @Test("Speech text with a comma and a colon stays whole")
    func speechWithPunctuation() {
        let text = "Every 2 s: 100 ms white flash and 100 ms 1 kHz beep, started together."
        let message = "SEND req:[0x7c6d3d0d20] OutputRequest:\nAction: '\(text)'"
        #expect(Line.parse(message) == .speech(parts: [text]))
    }

    @Test("The speech queue running an utterance is the voice starting")
    func speechStarted() {
        let message = "Run Item => Utterance [ id: DOLEpZ, voice: <nil>, priority: 0, behavior: stop, isoBehavior: replace]"
        #expect(Line.parse(message) == .speechStarted(utterance: "DOLEpZ"))
        #expect(Line.parse("Run Item => Utterance") == .speechStarted(utterance: nil))
    }

    @Test("The synthesizer completing an utterance names it")
    func speechCompleted() {
        #expect(Line.parse("Completed utterance with id c1knth") == .speechCompleted(utterance: "c1knth"))
        #expect(Line.parse("Completed utterance with id ") == .unrecognized(marker: "Completed utterance with id"))
    }

    @Test("The audio queue stopping says whether the voice was cut, by its pending buffers")
    func speechStopped() {
        #expect(Line.parse("Stopping audio queue, canceling 0 pending buffers") == .speechStopped(cut: false))
        #expect(Line.parse("Stopping audio queue, canceling 3 pending buffers") == .speechStopped(cut: true))
    }

    @Test("An audio queue stop without a buffer count is unrecognized")
    func speechStoppedWithoutCount() {
        #expect(Line.parse("Stopping audio queue, canceling pending buffers") == .unrecognized(marker: "Stopping audio queue"))
    }

    @Test("The speech queue's other states are not lines the reader uses")
    func speechQueueNoise() {
        #expect(Line.parse("State => running") == nil)
        #expect(Line.parse("WorkItems => []") == nil)
    }

    @Test("A request whose actions are all empty is speech with no parts")
    func emptyActions() {
        #expect(Line.parse("SEND req:[0x1] OutputRequest:\nAction: ''") == .speech(parts: []))
    }

    @Test("OutputRequest without any Action line is unrecognized")
    func requestWithoutAction() {
        #expect(Line.parse("SEND req:[0x1] OutputRequest:") == .unrecognized(marker: "OutputRequest"))
    }

    @Test("Cursor on iOS 26 with an integer frame")
    func ios26Cursor() {
        let message = "Will set element: VOTElement 0xcca541f20 { <AXUIElement: 0xccaa9e6a0> } Permissions {{593, 36}, {127, 36}} com.trail.sample.nativeios"
        let expected = VoiceOverLogCursor(
            label: "Permissions",
            frame: CGRect(x: 593, y: 36, width: 127, height: 36),
            bundleID: "com.trail.sample.nativeios")
        #expect(Line.parse(message) == .cursor(expected))
    }

    @Test("Cursor on iOS 27 with long decimals")
    func ios27Cursor() {
        let message = "Will set element: VOTElement 0x7c6c6aa000 { <AXUIElement: 0x7c6ca15740> } Sound {{170.66666666666666, 70.666666666666657}, {51.333333333333343, 20.666666666666671}} com.trail.sample.nativeios"
        guard case .cursor(let cursor)? = Line.parse(message) else {
            Issue.record("expected a cursor")
            return
        }
        #expect(cursor.label == "Sound")
        #expect(cursor.frame == CGRect(x: 170.66666666666666, y: 70.666666666666657, width: 51.333333333333343, height: 20.666666666666671))
        #expect(cursor.bundleID == "com.trail.sample.nativeios")
    }

    @Test("Cursor label with a comma and a colon")
    func cursorLabelWithPunctuation() {
        let message = "Will set element: VOTElement 0x7c6c9c7380 { <AXUIElement: 0x7c6ca355f0> } Every 2 s: 100 ms white flash and 100 ms 1 kHz beep, started together. {{43.833333333333343, 402.33333333333337}, {305.33333333333326, 30.333333333333314}} com.trail.sample.nativeios"
        guard case .cursor(let cursor)? = Line.parse(message) else {
            Issue.record("expected a cursor")
            return
        }
        #expect(cursor.label == "Every 2 s: 100 ms white flash and 100 ms 1 kHz beep, started together.")
        #expect(cursor.bundleID == "com.trail.sample.nativeios")
    }

    @Test("Will set element without a frame is unrecognized")
    func cursorWithoutFrame() {
        let message = "Will set element: VOTElement 0x1 { <AXUIElement: 0x2> } Journeys com.trail.sample.nativeios"
        #expect(Line.parse(message) == .unrecognized(marker: "Will set element"))
    }

    @Test("Lines the reader does not use are nil")
    func ignoredLines() {
        #expect(Line.parse("Proposing current element: VOTElement 0xcca542a00 { <AXUIElement: 0xccaa9f720> } Journeys {{489, 36}, {104, 36}} com.trail.sample.nativeios") == nil)
        #expect(Line.parse("Task is marked complete: <_AXMOutputRequestTask: 0xcca8cbb00> -> 1") == nil)
        #expect(Line.parse("Key State: 1, Character(s):  [0], Command: VOTEventCommandNextElement, Single Letter State: 0") == nil)
    }

    @Test("An app announcement reads text, pid and process name from the note")
    func announcement() {
        let message = "VoiceOver Received note: Announcement. Data:{\n    data = \"Trail announcement: saved\";\n    pid = 1621;\n    processName = \"Trail Native Sample iOS\";\n    senderPid = 1621;\n}"
        #expect(Line.parse(message) == .announcement(VoiceOverLogAnnouncement(
            text: "Trail announcement: saved", pid: 1621, processName: "Trail Native Sample iOS")))
    }

    @Test("An announcement text with an escaped quote and backslash is unescaped")
    func announcementEscapes() {
        let message = "VoiceOver Received note: Announcement. Data:{\n    data = \"He said \\\"hi\\\" \\\\ ok\";\n    pid = 7;\n}"
        #expect(Line.parse(message) == .announcement(VoiceOverLogAnnouncement(
            text: "He said \"hi\" \\ ok", pid: 7, processName: nil)))
    }

    @Test("An announcement with a null or missing data is unrecognized")
    func announcementWithoutText() {
        let null = "VoiceOver Received note: Announcement. Data:{\n    data = \"<null>\";\n    pid = 7;\n}"
        #expect(Line.parse(null) == .unrecognized(marker: "Announcement"))
        #expect(Line.parse("VoiceOver Received note: Announcement. Data:{\n    pid = 7;\n}") == .unrecognized(marker: "Announcement"))
    }

    @Test("Other notes are not used")
    func otherNotes() {
        #expect(Line.parse("VoiceOver Received note: Layout Changed. Data:{\n    data = \"<null>\";\n    pid = 35;\n}") == nil)
    }
}
