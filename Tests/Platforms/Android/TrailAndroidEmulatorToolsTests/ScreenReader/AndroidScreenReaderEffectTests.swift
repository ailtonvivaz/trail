import Foundation
import Testing
import TrailAndroidEmulatorTools
import TrailAndroidShared
import TrailAndroidToolsShared
import TrailRuntime
import TrailTools

/// An honest receipt: a command whose shortcut or gesture never reached TalkBack (scrcpy on a
/// phone) moves no focus and says nothing, and the receipt says so instead of a bare success.
@Suite("Android screen reader receipt effect")
struct AndroidScreenReaderEffectTests {
    @Test("A speech timeout after TalkBack dispatch must not invite another command")
    func receiptTimeout() async {
        let operation = TrailErrorDetail(key: "operation", value: "android-runner-screen-reader-events")
        let timeout = TrailError(code: .timeout, message: "Timed out", retryable: true, details: [operation])
        let expected = TrailError(
            code: .actionOutcomeUnknown,
            message: "The TalkBack command was sent, but its result could not be confirmed.",
            retryable: false,
            details: [operation],
            causes: [.timeout]
        )
        await #expect(throws: expected) {
            _ = try await AndroidEmulatorToolsProvider.afterTalkBackDispatch { throw timeout }
        }
        await #expect(throws: CancellationError.self) {
            _ = try await AndroidEmulatorToolsProvider.afterTalkBackDispatch { throw CancellationError() }
        }
    }

    private static func focus(_ left: Int, viewID: String? = "id/a", text: String? = "A", package: String? = nil) throws
        -> AndroidRunnerScreenReaderEvents.Focus
    {
        var object: [String: Any] = ["left": left, "top": 0, "right": left + 100, "bottom": 50]
        if let viewID { object["viewID"] = viewID }
        if let package { object["packageName"] = package }
        if let text { object["text"] = text }
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(AndroidRunnerScreenReaderEvents.Focus.self, from: data)
    }

    @Test("A focus from another app cannot borrow an element with the same bounds")
    func focusAcrossApplications() throws {
        let rect = try ScreenRect(x: 0, y: 0, width: 100, height: 50)
        let tree = try AccessibilityTreePayload(
            geometry: ScreenGeometry(
                viewportInScreenPoints: rect, pixelSize: ScreenPixelSize(width: 100, height: 50), scale: 1
            ),
            nodes: [
                AccessibilityNode(index: 0, depth: 0, frameInScreenPoints: rect, applicationID: "com.example.dialog"),
                AccessibilityNode(index: 1, depth: 1, frameInScreenPoints: rect, applicationID: "com.example.app"),
            ],
            applicationID: "com.example.app"
        )
        let old = try Self.focus(0, package: "com.example.previous")
        let dialog = try Self.focus(0, package: "com.example.dialog")
        #expect(AndroidEmulatorToolsProvider.cursor(from: old, in: tree) == nil)
        #expect(AndroidEmulatorToolsProvider.cursor(from: dialog, in: tree)?.elementID == "e0")
    }

    private static let phrase = ScreenReaderUtterance(
        text: "Save, button", timestamp: Date(timeIntervalSince1970: 0), mark: ScreenReaderSpeechMark(1)
    )

    @Test("Nothing changed: none")
    func none() throws {
        let focus = try Self.focus(0)
        #expect(AndroidEmulatorToolsProvider.effect(focusBefore: focus, focusAfter: focus, utterances: []) == .none)
        #expect(AndroidEmulatorToolsProvider.effect(focusBefore: nil, focusAfter: nil, utterances: []) == .none)
    }

    @Test("Another element under the focus: focusMoved, with or without speech")
    func moved() throws {
        let effect = AndroidEmulatorToolsProvider.effect(
            focusBefore: try Self.focus(0), focusAfter: try Self.focus(200), utterances: [Self.phrase]
        )
        #expect(effect == .focusMoved)
        #expect(AndroidEmulatorToolsProvider.effect(focusBefore: nil, focusAfter: try Self.focus(0), utterances: []) == .focusMoved)
    }

    @Test("An activated item that opened another screen is an effect, even before any speech")
    func screenChanged() throws {
        let focus = try Self.focus(0)
        #expect(AndroidEmulatorToolsProvider.effect(
            focusBefore: focus, focusAfter: focus, screenChanged: true, utterances: []
        ) == .screenChanged)
        #expect(AndroidEmulatorToolsProvider.effect(
            focusBefore: focus, focusAfter: try Self.focus(200), screenChanged: true, utterances: []
        ) == .focusMoved)
    }

    @Test("Commands that may open a screen wait longer for the first phrase")
    func navigatingWait() {
        #expect(AndroidEmulatorToolsProvider.speechWait(for: .activate) == .milliseconds(3_000))
        #expect(AndroidEmulatorToolsProvider.speechWait(for: .escape) == .milliseconds(3_000))
        #expect(AndroidEmulatorToolsProvider.speechWait(for: .next) == .milliseconds(1_000))
    }

    @Test("Same element whose text changed (a toggled checkbox) only spoke")
    func sameElementSpoke() throws {
        let effect = AndroidEmulatorToolsProvider.effect(
            focusBefore: try Self.focus(0, text: "Off"), focusAfter: try Self.focus(0, text: "On"), utterances: [Self.phrase]
        )
        #expect(effect == .spoke)
    }
}

@Suite("Android screen reader command chords")
struct AndroidScreenReaderChordTests {
    @Test("Each keymap picks its own chord; Back has none in Enhanced and goes as the system's Back")
    func chordsPerKeymap() throws {
        func chord(_ command: ScreenReaderCommand, _ keymap: AndroidTalkBackKeymap) throws -> AndroidTalkBackShortcut? {
            if case let .shortcut(shortcut) = try AndroidEmulatorToolsProvider.talkBackPath(for: command, keymap: keymap) {
                return shortcut
            }
            return nil
        }
        #expect(try chord(.activate, .standard) == .activate)
        #expect(try chord(.activate, .enhanced) == .enhancedActivate)
        #expect(try chord(.next, .enhanced) == .enhancedNext)
        #expect(try chord(.escape, .standard) == .back)
        #expect(try chord(.escape, .enhanced) == nil)
        if case .systemBack = try AndroidEmulatorToolsProvider.talkBackPath(for: .escape, keymap: .enhanced) {} else {
            Issue.record("Enhanced escape must be the system Back")
        }
        #expect(try chord(.scrollDown, .enhanced) == nil)
    }
}
