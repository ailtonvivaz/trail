import CoreGraphics
import Foundation
import Synchronization
import Testing
import TrailIOSDevice
import TrailIOSShared
import TrailRuntime
import TrailTools
@testable import TrailIOSDeviceTools

private final class FakeVoiceOver: IOSDeviceVoiceOverControlling, Sendable {
    enum Call: Sendable, Hashable {
        case read
        case set(Bool)
    }

    private struct State: Sendable {
        var enabled: Bool
        var calls: [Call] = []
        var failure: IOSDeviceServiceFailure?
    }

    private let state: Mutex<State>

    init(enabled: Bool, failure: IOSDeviceServiceFailure? = nil) {
        state = Mutex(State(enabled: enabled, failure: failure))
    }

    var calls: [Call] { state.withLock { $0.calls } }
    var enabled: Bool { state.withLock { $0.enabled } }

    func isEnabled() async throws -> Bool {
        try state.withLock { state in
            state.calls.append(.read)
            if let failure = state.failure { throw failure }
            return state.enabled
        }
    }

    func setEnabled(_ enabled: Bool) async throws {
        state.withLock { state in
            state.calls.append(.set(enabled))
            state.enabled = enabled
        }
    }
}

private final class FakeMultiTouchSender: IOSDeviceMultiTouchSending, Sendable {
    private struct State: Sendable {
        var sent: [[IOSDeviceTouchContact]] = []
        var failAtIndex: Int?
        var didFail = false
        var failure: any Error = IOSDeviceInputFailure.unavailable("link dropped")
        var failReleaseWith: (any Error)?
    }

    private let state: Mutex<State>

    init(
        failAtIndex: Int? = nil,
        failure: any Error = IOSDeviceInputFailure.unavailable("link dropped"),
        failReleaseWith: (any Error)? = nil
    ) {
        state = Mutex(State(failAtIndex: failAtIndex, failure: failure, failReleaseWith: failReleaseWith))
    }

    var sent: [[IOSDeviceTouchContact]] { state.withLock { $0.sent } }

    func sendTouchContacts(_ contacts: [IOSDeviceTouchContact]) async throws {
        try state.withLock { state in
            let index = state.sent.count
            if state.didFail,
               let releaseFailure = state.failReleaseWith,
               !contacts.isEmpty,
               contacts.allSatisfy({ !$0.touching })
            {
                throw releaseFailure
            }
            if !state.didFail, let failAt = state.failAtIndex, index == failAt {
                state.didFail = true
                throw state.failure
            }
            state.sent.append(contacts)
        }
    }
}

private final class FakeKeyChordSender: IOSDeviceKeyChordSending, Sendable {
    private let state = Mutex<[[UInt16]]>([])
    var sent: [[UInt16]] { state.withLock { $0 } }

    func sendKeyChord(_ usages: [UInt16]) async throws {
        state.withLock { $0.append(usages) }
    }
}

/// A reader of VoiceOver's log in memory: tests say phrases and move the cursor as the device would.
private final class FakeSpeechReader: IOSDeviceVoiceOverSpeechReading, Sendable {
    private struct State: Sendable {
        var phrases: [VoiceOverPhrase] = []
        var cursor: VoiceOverCursor?
        var startFailure: IOSDeviceVoiceOverSpeechFailure?
        var continuations: [AsyncStream<Void>.Continuation] = []
        var lastMark: UInt64 = 0
        var announcements: [VoiceOverAnnouncement] = []
        var starts = 0
    }

    private let state: Mutex<State>

    init(cursor: VoiceOverCursor? = nil, startFailure: IOSDeviceVoiceOverSpeechFailure? = nil) {
        state = Mutex(State(cursor: cursor, startFailure: startFailure))
    }

    var starts: Int { state.withLock { $0.starts } }

    func start() async throws {
        try state.withLock { state in
            state.starts += 1
            if let failure = state.startFailure { throw failure }
        }
    }

    func speech(since mark: UInt64?) async -> (phrases: [VoiceOverPhrase], next: UInt64) {
        state.withLock { state in
            let selected = mark.map { since in state.phrases.filter { $0.mark > since } } ?? state.phrases
            return (selected, max(mark ?? 0, state.lastMark))
        }
    }

    func announcements(since mark: UInt64?) async -> (items: [VoiceOverAnnouncement], next: UInt64) {
        state.withLock { state in
            let selected = mark.map { since in state.announcements.filter { $0.mark > since } } ?? state.announcements
            return (selected, max(mark ?? 0, state.announcements.last?.mark ?? 0))
        }
    }

    func announce(_ text: String, pid: UInt32? = 1621) {
        state.withLock { state in
            let mark = (state.announcements.last?.mark ?? 0) + 1
            state.announcements.append(.init(
                text: text, time: Date(timeIntervalSince1970: 200), mark: mark, pid: pid, processName: "Sample"
            ))
        }
    }

    func cursor() async -> VoiceOverCursor? { state.withLock { $0.cursor } }

    func changes() async -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        state.withLock { $0.continuations.append(continuation) }
        return stream
    }

    /// One utterance: its parts share `request`.
    func say(_ parts: [String], request: UInt64) {
        let continuations = state.withLock { state -> [AsyncStream<Void>.Continuation] in
            for part in parts {
                state.lastMark += 1
                state.phrases.append(.init(
                    text: part, time: Date(timeIntervalSince1970: 100), mark: state.lastMark, request: request
                ))
            }
            return state.continuations
        }
        continuations.forEach { $0.yield() }
    }

    func focus(_ cursor: VoiceOverCursor) {
        let continuations = state.withLock { state -> [AsyncStream<Void>.Continuation] in
            state.cursor = cursor
            return state.continuations
        }
        continuations.forEach { $0.yield() }
    }
}

/// A key press that makes VoiceOver move to `cursor` and say `parts`, as the device does.
private final class SpeakingKeySender: IOSDeviceKeyChordSending, Sendable {
    let reader: FakeSpeechReader
    let cursor: VoiceOverCursor?
    let parts: [String]
    let sent = Mutex<[[UInt16]]>([])

    init(reader: FakeSpeechReader, cursor: VoiceOverCursor?, parts: [String]) {
        self.reader = reader
        self.cursor = cursor
        self.parts = parts
    }

    func sendKeyChord(_ usages: [UInt16]) async throws {
        sent.withLock { $0.append(usages) }
        if let cursor { reader.focus(cursor) }
        if !parts.isEmpty { reader.say(parts, request: 1) }
    }
}

private let fastTiming = IOSDeviceScreenReaderTiming(
    quiet: .milliseconds(30), wait: .milliseconds(400), navigatingWait: .milliseconds(800)
)

private func cursor(_ x: Double, _ y: Double, _ width: Double, _ height: Double, label: String = "Row") -> VoiceOverCursor {
    .init(
        label: label,
        frame: CGRect(x: x, y: y, width: width, height: height),
        bundleID: "com.trail.sample.nativeios",
        time: Date(timeIntervalSince1970: 100)
    )
}

/// The reading as the provider hands it over once the connection answered the screen's viewport (400x800 points).
private func viewportReading(_ reading: IOSDeviceScreenReaderReading) -> IOSDeviceScreenReaderReading {
    var copy = reading
    copy.viewport = try? ScreenRect(x: 0, y: 0, width: 400, height: 800)
    return copy
}

private func tree() throws -> AccessibilityTreePayload {
    try AccessibilityTreePayload(
        geometry: ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 400, height: 800), scale: 2
        ),
        nodes: [
            AccessibilityNode(index: 0, depth: 0, label: "Screen", frameInScreenPoints: ScreenRect(x: 0, y: 0, width: 400, height: 800)),
            AccessibilityNode(index: 3, depth: 1, label: "Row", frameInScreenPoints: ScreenRect(x: 20, y: 100, width: 360, height: 40)),
        ]
    )
}

private final class RecordingPause: @unchecked Sendable {
    private let state = Mutex<[Duration]>([])
    var recorded: [Duration] { state.withLock { $0 } }

    func call(_ duration: Duration) async throws {
        state.withLock { $0.append(duration) }
    }
}

@Suite("Physical iOS device screen reader (2.4)")
struct IOSDeviceScreenReaderToolsTests {
    @Test("State reads VoiceOver")
    func readsState() async throws {
        let state = try await IOSDeviceToolsProvider.readScreenReaderState(controller: FakeVoiceOver(enabled: true))
        #expect(state == ScreenReaderState(enabled: true, reader: .voiceOver))
    }

    @Test("Without confirmation nothing changes and the effect is screenReader.toggle")
    func unconfirmedChangesNothing() async throws {
        let voiceOver = FakeVoiceOver(enabled: false)
        let guardrail = FakeChangeGuard(confirms: false)
        do {
            _ = try await IOSDeviceToolsProvider.setScreenReader(true, controller: voiceOver, changeGuard: guardrail)
            Issue.record("Expected confirmation_required")
        } catch let error as TrailError {
            #expect(error.code == .confirmationRequired)
            #expect(error.details.contains { $0.value == ConfirmableEffect.screenReaderToggle.rawValue })
        }
        #expect(voiceOver.enabled == false)
        #expect(!voiceOver.calls.contains(.set(true)))
        #expect(guardrail.events.isEmpty)
    }

    @Test("Confirmed: records the original BEFORE the change, then toggles and reads back")
    func confirmedToggles() async throws {
        let voiceOver = FakeVoiceOver(enabled: false)
        let guardrail = FakeChangeGuard()
        let state = try await IOSDeviceToolsProvider.setScreenReader(true, controller: voiceOver, changeGuard: guardrail)
        #expect(state.enabled)
        #expect(guardrail.events.count == 2)
        #expect(guardrail.events.first == .confirm(.screenReaderToggle))
        if case let .record(key, original)? = guardrail.events.last {
            #expect(key == .screenReaderVoiceOver)
            #expect(try JSONDecoder().decode(IOSDeviceVoiceOverRestore.self, from: original).enabled == false)
        } else {
            Issue.record("Expected the ledger record second")
        }
        #expect(voiceOver.calls == [.read, .set(true), .read])
    }

    @Test("Already in the asked state: no confirmation, no record, no change")
    func idempotent() async throws {
        let voiceOver = FakeVoiceOver(enabled: true)
        let guardrail = FakeChangeGuard()
        let state = try await IOSDeviceToolsProvider.setScreenReader(true, controller: voiceOver, changeGuard: guardrail)
        #expect(state.enabled)
        #expect(guardrail.events.isEmpty)
        #expect(voiceOver.calls == [.read])
    }

    @Test("A device that cannot be read is not changed")
    func unreadableIsNotChanged() async throws {
        let voiceOver = FakeVoiceOver(enabled: false, failure: .unavailable("gone"))
        let guardrail = FakeChangeGuard()
        await #expect(throws: IOSDeviceServiceFailure.self) {
            _ = try await IOSDeviceToolsProvider.setScreenReader(true, controller: voiceOver, changeGuard: guardrail)
        }
        #expect(guardrail.events.isEmpty)
        #expect(!voiceOver.calls.contains(.set(true)))
    }

    @Test("The ledger keeps the FIRST original of the Session")
    func ledgerKeepsFirstOriginal() throws {
        let ledger = InMemoryDeviceRestoreLedger()
        let deviceID = try DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008130-001C")
        for original in [false, true] {
            try ledger.record(
                DeviceRestoreEntry(
                    key: .screenReaderVoiceOver,
                    original: try JSONEncoder().encode(IOSDeviceVoiceOverRestore(enabled: original)),
                    lifetime: .session,
                    owner: DeviceRestoreProcess.owner,
                    sessionID: "session",
                    recordedAt: Date()
                ),
                for: deviceID
            )
        }
        let entries = try ledger.entries(for: deviceID)
        #expect(entries.count == 1)
        #expect(try JSONDecoder().decode(IOSDeviceVoiceOverRestore.self, from: entries[0].original).enabled == false)
    }

    @Test("The speech stream and element cursorMove are physical_unsupported")
    func unsupportedOperations() {
        for operation in [
            ScreenReaderOperation.speechStream,
            ScreenReaderOperation.cursorMove,
        ] {
            let error = IOSDeviceToolsProvider.screenReaderUnsupported(operation)
            #expect(error.code == .capabilityUnavailable)
            #expect(error.details.contains { $0.key == "reason" && $0.value == "physical_unsupported" })
            #expect(error.details.contains { $0.key == "operation" && $0.value == operation })
        }
    }

    @Test("The capability is degraded: state, enable, disable, cursorMove, cursorRead, speechRead, announcementsRead and all 16 commands ready; stream physical_unsupported")
    func availability() {
        let capability = IOSDeviceStateCapabilities.screenReader()
        #expect(capability.status == .degraded)
        #expect(capability.diagnostic?.code == "physical_unsupported")
        let ready = capability.operations.filter { $0.status == .ready }.map(\.id)
        let expectedReady = Set([
            ScreenReaderOperation.state,
            ScreenReaderOperation.enable,
            ScreenReaderOperation.disable,
            ScreenReaderOperation.cursorMove,
            ScreenReaderOperation.cursorRead,
            ScreenReaderOperation.speechRead,
            ScreenReaderOperation.announcementsRead,
        ] + ScreenReaderCommand.allCases.map(ScreenReaderOperation.command))
        #expect(Set(ready) == expectedReady)
        let unavailable = capability.operations.filter { $0.status == .unavailable }
        #expect(Set(unavailable.map(\.id)) == [
            ScreenReaderOperation.speechStream,
        ])
        #expect(unavailable.allSatisfy { $0.diagnostic?.code == "physical_unsupported" })
    }

    @Test("Where VoiceOver does not read host touches (iOS 26), point cursorMove is physical_unsupported and the commands stay ready")
    func availabilityWithoutHostTouch() {
        let capability = IOSDeviceStateCapabilities.screenReader(voiceOverReadsHostTouch: false)
        let cursorMove = capability.operations.first { $0.id == ScreenReaderOperation.cursorMove }
        #expect(cursorMove?.status == .unavailable)
        #expect(cursorMove?.diagnostic?.code == "physical_unsupported")
        let ready = Set(capability.operations.filter { $0.status == .ready }.map(\.id))
        #expect(ready == Set([
            ScreenReaderOperation.state,
            ScreenReaderOperation.enable,
            ScreenReaderOperation.disable,
            ScreenReaderOperation.cursorRead,
            ScreenReaderOperation.speechRead,
            ScreenReaderOperation.announcementsRead,
        ] + ScreenReaderCommand.allCases.map(ScreenReaderOperation.command)))
    }

    // MARK: - B24: key chords

    @Test("Every one of the 16 commands has a non-empty chord: modifiers first, one key last", arguments: ScreenReaderCommand.allCases)
    func everyCommandHasAChord(command: ScreenReaderCommand) {
        let chord = IOSDeviceVoiceOverKeys.chord(for: command)
        #expect(!chord.isEmpty)
        #expect(chord.count <= 6)
        #expect(Set(chord).count == chord.count)
        // Modifiers (0xE0...0xE7) come first and exactly one non-modifier key comes last.
        let modifiers = chord.prefix { (0xE0...0xE7).contains($0) }
        #expect(chord.count - modifiers.count == 1)
        #expect(chord.last.map { !(0xE0...0xE7).contains($0) } == true)
    }

    @Test("The chords match the hardware table")
    func chordsMatchHardwareTable() {
        let control = IOSDeviceVoiceOverKeys.control
        let shift = IOSDeviceVoiceOverKeys.shift
        let option = IOSDeviceVoiceOverKeys.option
        let command = IOSDeviceVoiceOverKeys.command
        let table: [ScreenReaderCommand: [UInt16]] = [
            .next: [control, option, 0x4F],
            .previous: [control, option, 0x50],
            .first: [control, option, 0x4A],
            .last: [control, option, 0x4D],
            .activate: [control, option, 0x2C],
            .longPress: [control, option, shift, 0x10],
            .rotorNext: [control, option, command, 0x4F],
            .rotorPrevious: [control, option, command, 0x50],
            .rotorDown: [control, option, command, 0x51],
            .rotorUp: [control, option, command, 0x52],
            .escape: [0x29],
            .magicTap: [control, option, 0x2D],
            .scrollUp: [option, 0x52],
            .scrollDown: [option, 0x51],
            .scrollLeft: [option, 0x50],
            .scrollRight: [option, 0x4F],
        ]
        #expect(Set(table.keys) == Set(ScreenReaderCommand.allCases))
        for (command, chord) in table {
            #expect(IOSDeviceVoiceOverKeys.chord(for: command) == chord, "\(command)")
        }
        #expect(IOSDeviceVoiceOverKeys.voiceOver == [control, option])
    }

    // MARK: - Exploring a point: gesture frames and execution

    @Test("Exploring a point is a one-finger tap: down, then up, with the holds verified on hardware")
    func explorePointFrames() throws {
        let point = try NormalizedPoint(x: 0.25, y: 0.75)
        let explore = IOSDeviceVoiceOverGestures.frames(forExplorePoint: point)
        #expect(explore.count == 2)
        #expect(explore[0].hold == .milliseconds(30))
        #expect(explore[1].hold == .milliseconds(30))
        #expect(explore[0].contacts == [IOSDeviceTouchContact(id: 2, touching: true, point: IOSDevicePanelPoint(normalized: point))])
        #expect(explore[1].contacts == [IOSDeviceTouchContact(id: 2, touching: false, point: IOSDevicePanelPoint(normalized: point))])
    }

    @Test("Performing frames sends every frame and pauses by each frame's hold")
    func performSendsAllFrames() async throws {
        let frames = IOSDeviceVoiceOverGestures.frames(forExplorePoint: try NormalizedPoint(x: 0.5, y: 0.5))
        let sender = FakeMultiTouchSender()
        let pause = RecordingPause()
        try await IOSDeviceVoiceOverGestures.perform(frames: frames, using: sender, pause: pause.call)
        #expect(sender.sent == frames.map(\.contacts))
        #expect(pause.recorded == frames.map(\.hold))
    }

    @Test("Failure mid-gesture sends a release frame for active contacts before rethrowing")
    func failureMidGestureReleasesActiveContacts() async throws {
        let frames = IOSDeviceVoiceOverGestures.frames(forExplorePoint: try NormalizedPoint(x: 0.5, y: 0.5))
        let sender = FakeMultiTouchSender(failAtIndex: 1, failure: IOSDeviceInputFailure.unavailable("link dropped"))
        let pause = RecordingPause()

        await #expect(throws: IOSDeviceInputFailure.self) {
            try await IOSDeviceVoiceOverGestures.perform(frames: frames, using: sender, pause: pause.call)
        }

        // Frame 0 succeeded; frame 1 failed; then a release frame for frame 0's active contacts ran.
        #expect(sender.sent.count == 2)
        let expectedRelease = frames[0].contacts.map {
            IOSDeviceTouchContact(id: $0.id, touching: false, point: $0.point)
        }
        #expect(sender.sent.last == expectedRelease)
    }

    @Test("Failure on the first frame does not send a spurious release")
    func failureBeforeAnyContactDoesNotRelease() async throws {
        let frames = IOSDeviceVoiceOverGestures.frames(forExplorePoint: try NormalizedPoint(x: 0.5, y: 0.5))
        let sender = FakeMultiTouchSender(failAtIndex: 0, failure: IOSDeviceInputFailure.unavailable("down"))
        let pause = RecordingPause()

        await #expect(throws: IOSDeviceInputFailure.self) {
            try await IOSDeviceVoiceOverGestures.perform(frames: frames, using: sender, pause: pause.call)
        }
        #expect(sender.sent.isEmpty)
    }

    @Test("Cancellation during a pause mid-gesture releases active contacts before rethrowing CancellationError")
    func cancellationMidGestureReleasesActiveContacts() async throws {
        let frames = IOSDeviceVoiceOverGestures.frames(forExplorePoint: try NormalizedPoint(x: 0.5, y: 0.5))
        let sender = FakeMultiTouchSender()

        await #expect(throws: CancellationError.self) {
            try await IOSDeviceVoiceOverGestures.perform(frames: frames, using: sender) { _ in
                throw CancellationError()
            }
        }
        #expect(sender.sent.count == 2)
        #expect(sender.sent[0] == frames[0].contacts)
        #expect(sender.sent[1] == frames[0].contacts.map {
            IOSDeviceTouchContact(id: $0.id, touching: false, point: $0.point)
        })
    }

    @Test("A failed cleanup release does not mask the original failure")
    func releaseFailureDoesNotMaskOriginalError() async throws {
        let frames = IOSDeviceVoiceOverGestures.frames(forExplorePoint: try NormalizedPoint(x: 0.5, y: 0.5))
        let sender = FakeMultiTouchSender(
            failAtIndex: 1,
            failure: IOSDeviceInputFailure.timeout("ack timeout"),
            failReleaseWith: IOSDeviceInputFailure.tunnelLost("gone")
        )
        do {
            try await IOSDeviceVoiceOverGestures.perform(frames: frames, using: sender) { _ in }
            Issue.record("Expected timeout error")
        } catch let failure as IOSDeviceInputFailure {
            #expect(failure == .timeout("ack timeout"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    // MARK: - Provider behavior & error mapping

    @Test("Command and point cursorMove fail with screen_reader_state_mismatch when VoiceOver is off without sending anything")
    func rejectsWhenVoiceOverIsOff() async throws {
        let voiceOver = FakeVoiceOver(enabled: false)
        let touchSender = FakeMultiTouchSender()
        let keySender = FakeKeyChordSender()

        do {
            _ = try await IOSDeviceToolsProvider.performScreenReaderCommand(
                .next, controller: voiceOver, keySender: keySender, reader: FakeSpeechReader()
            )
            Issue.record("Expected screen_reader_state_mismatch")
        } catch let error as TrailError {
            #expect(error.code == .screenReaderStateMismatch)
        }

        do {
            _ = try await IOSDeviceToolsProvider.moveScreenReaderCursor(
                to: .point(try NormalizedPoint(x: 0.5, y: 0.5)),
                controller: voiceOver,
                touchSender: touchSender,
                voiceOverReadsHostTouch: true,
                reader: FakeSpeechReader(),
                pause: { _ in }
            )
            Issue.record("Expected screen_reader_state_mismatch")
        } catch let error as TrailError {
            #expect(error.code == .screenReaderStateMismatch)
        }

        #expect(touchSender.sent.isEmpty)
        #expect(keySender.sent.isEmpty)
    }

    @Test("A command with VoiceOver on sends its chord and returns the keyboard path; a silent reader gives an empty receipt", arguments: ScreenReaderCommand.allCases)
    func commandSendsChordAndReturnsKeyboardPath(command: ScreenReaderCommand) async throws {
        let voiceOver = FakeVoiceOver(enabled: true)
        let keySender = FakeKeyChordSender()
        let reading = try await IOSDeviceToolsProvider.performScreenReaderCommand(
            command,
            controller: voiceOver,
            keySender: keySender,
            reader: FakeSpeechReader(),
            timing: IOSDeviceScreenReaderTiming(quiet: .milliseconds(5), wait: .milliseconds(20), navigatingWait: .milliseconds(20))
        )
        let payload = IOSDeviceToolsProvider.payload(from: reading)
        #expect(payload.path == .keyboard)
        #expect(payload.cursor == nil)
        #expect(payload.utterances.isEmpty)
        #expect(payload.effect == nil)
        #expect(keySender.sent == [IOSDeviceVoiceOverKeys.chord(for: command)])
    }

    // On a physical iPhone, Next pressed while VoiceOver still read waited for it to go quiet: the command read its
    // speech inside the device call, holding the device's order.
    @Test("Sending a command returns once its chord is sent, before any wait for speech", .timeLimit(.minutes(1)))
    func sendReturnsBeforeSpeechWait() async throws {
        let keySender = FakeKeyChordSender()
        let neverQuiet = IOSDeviceScreenReaderTiming(quiet: .seconds(600), wait: .seconds(600), navigatingWait: .seconds(600))

        let sent = try await IOSDeviceToolsProvider.sendScreenReaderCommand(
            .next, controller: FakeVoiceOver(enabled: true), keySender: keySender, reader: FakeSpeechReader(), timing: neverQuiet
        )

        #expect(keySender.sent == [IOSDeviceVoiceOverKeys.chord(for: .next)])
        #expect(sent.path == .keyboard)
        #expect(sent.reader != nil)
    }

    @Test("The receipt has the speech after the key and the cursor with its frame normalized by the screen, no element id, and says the focus moved")
    func receiptWithSpeechAndCursor() async throws {
        let reader = FakeSpeechReader(cursor: cursor(20, 50, 360, 40, label: "Before"))
        reader.say(["old"], request: 1)
        let keySender = SpeakingKeySender(reader: reader, cursor: cursor(20, 100, 360, 40), parts: ["Row", "Button"])
        let reading = try await IOSDeviceToolsProvider.performScreenReaderCommand(
            .next, controller: FakeVoiceOver(enabled: true), keySender: keySender, reader: reader, timing: fastTiming
        )
        #expect(reader.starts == 1)
        #expect(keySender.sent.withLock { $0 } == [IOSDeviceVoiceOverKeys.chord(for: .next)])
        // "old" was said before the key: not part of the receipt.
        #expect(reading.utterances.map(\.text) == ["Row", "Button"])
        // The viewport comes with the input (cached geometry); no tree is involved in building the receipt.
        let payload = IOSDeviceToolsProvider.payload(from: viewportReading(reading))
        #expect(payload.path == .keyboard)
        #expect(payload.utterances.map(\.mark) == [ScreenReaderSpeechMark(2), ScreenReaderSpeechMark(3)])
        #expect(payload.cursor?.elementID == nil)
        #expect(payload.cursor?.label == "Row")
        #expect(payload.cursor?.applicationID == "com.trail.sample.nativeios")
        #expect(payload.cursor?.frame == (try NormalizedRect(x: 0.05, y: 0.125, width: 0.9, height: 0.05)))
        #expect(payload.effect == .focusMoved)
    }

    @Test("Screen geometry unknown: the cursor keeps label and bundle without a frame; without the cursor before, no effect is claimed")
    func receiptWithoutGeometryOrCursorBefore() async throws {
        let reader = FakeSpeechReader()
        let keySender = SpeakingKeySender(reader: reader, cursor: cursor(20, 100, 360, 40), parts: ["Row"])
        let reading = try await IOSDeviceToolsProvider.performScreenReaderCommand(
            .next, controller: FakeVoiceOver(enabled: true), keySender: keySender, reader: reader, timing: fastTiming
        )
        // A connection that does not know its screen (the fake) leaves the viewport nil.
        let withGeometry = await reading.withViewport(FakeIOSDeviceState())
        #expect(withGeometry.viewport == nil)
        let payload = IOSDeviceToolsProvider.payload(from: withGeometry)
        #expect(payload.cursor == ScreenReaderCursor(label: "Row", applicationID: "com.trail.sample.nativeios"))
        #expect(payload.effect == nil)
        #expect(payload.utterances.map(\.text) == ["Row"])
    }

    @Test("A rotor command the log shows nothing of claims no effect instead of 'did not react'")
    func rotorCommandEffectUnknown() throws {
        let still = cursor(20, 50, 360, 40)
        let reading = IOSDeviceScreenReaderReading(
            path: .keyboard, utterances: [], cursorBefore: still, cursorAfter: still,
            viewport: try ScreenRect(x: 0, y: 0, width: 400, height: 800)
        )
        #expect(IOSDeviceToolsProvider.changesOnlyTheRotor(.rotorNext))
        #expect(!IOSDeviceToolsProvider.changesOnlyTheRotor(.next))
        #expect(IOSDeviceToolsProvider.payload(from: reading, effectKnown: false).effect == nil)
        #expect(IOSDeviceToolsProvider.payload(from: reading).effect == ScreenReaderCommandEffect.none)
    }

    @Test("A cursor frame outside the screen is clamped; a zero-size viewport leaves the frame out")
    func receiptFrameClampsOrDrops() throws {
        let reading = IOSDeviceScreenReaderReading(
            path: .keyboard, utterances: [], cursorBefore: nil, cursorAfter: cursor(380, 780, 100, 100),
            viewport: try ScreenRect(x: 0, y: 0, width: 400, height: 800)
        )
        let frame = try #require(IOSDeviceToolsProvider.payload(from: reading).cursor?.frame)
        #expect(frame.x + frame.width <= 1 && frame.y + frame.height <= 1)
    }

    @Test("The read cursor still matches the tree and gives the element id")
    func readCursorMatchesTree() throws {
        let mapped = IOSDeviceToolsProvider.cursor(cursor(20, 100, 360, 40), in: try tree())
        #expect(mapped.elementID == "e3")
    }

    @Test("A cursor that did not move but spoke is `spoke`")
    func receiptSpokeWithoutMove() async throws {
        let same = cursor(20, 100, 360, 40)
        let reader = FakeSpeechReader(cursor: same)
        let keySender = SpeakingKeySender(reader: reader, cursor: nil, parts: ["Scrolled"])
        let reading = try await IOSDeviceToolsProvider.performScreenReaderCommand(
            .scrollDown, controller: FakeVoiceOver(enabled: true), keySender: keySender, reader: reader, timing: fastTiming
        )
        #expect(IOSDeviceToolsProvider.payload(from: reading).effect == .spoke)
    }

    @Test("A reader that cannot start never blocks the key: it is sent and the receipt is empty")
    func readerFailureStillSendsTheKey() async throws {
        for failure in [
            IOSDeviceVoiceOverSpeechFailure(.votNotRunning),
            IOSDeviceVoiceOverSpeechFailure(.streamFailed("closed")),
            IOSDeviceVoiceOverSpeechFailure(.formatUnknown),
        ] {
            let keySender = FakeKeyChordSender()
            let reading = try await IOSDeviceToolsProvider.performScreenReaderCommand(
                .next,
                controller: FakeVoiceOver(enabled: true),
                keySender: keySender,
                reader: FakeSpeechReader(startFailure: failure),
                timing: fastTiming
            )
            let payload = IOSDeviceToolsProvider.payload(from: reading)
            #expect(keySender.sent == [IOSDeviceVoiceOverKeys.chord(for: .next)])
            #expect(payload.path == .keyboard)
            #expect(payload.cursor == nil)
            #expect(payload.utterances.isEmpty)
            #expect(payload.effect == nil)
        }
    }

    @Test("The receipt waits for quiet, not for the whole limit, and stops at the limit when nothing is said")
    func receiptTiming() async throws {
        let clock = ContinuousClock()
        let reader = FakeSpeechReader()
        let speaking = SpeakingKeySender(reader: reader, cursor: nil, parts: ["Hi"])
        let slow = IOSDeviceScreenReaderTiming(quiet: .milliseconds(30), wait: .seconds(5), navigatingWait: .seconds(5))
        let spoke = try await clock.measure {
            _ = try await IOSDeviceToolsProvider.performScreenReaderCommand(
                .next, controller: FakeVoiceOver(enabled: true), keySender: speaking, reader: reader, timing: slow
            )
        }
        #expect(spoke < .seconds(2))

        let silent = IOSDeviceScreenReaderTiming(quiet: .milliseconds(10), wait: .milliseconds(150), navigatingWait: .milliseconds(150))
        let quietReader = FakeSpeechReader()
        let waited = try await clock.measure {
            _ = try await IOSDeviceToolsProvider.performScreenReaderCommand(
                .next, controller: FakeVoiceOver(enabled: true), keySender: FakeKeyChordSender(), reader: quietReader, timing: silent
            )
        }
        #expect(waited >= .milliseconds(140))
    }

    @Test("Speech maps to utterances: one group per request, the reader's marks, its time")
    func speechMapping() async throws {
        let reader = FakeSpeechReader()
        reader.say(["Settings", "Button"], request: 1)
        reader.say(["Double tap to open"], request: 2)
        let all = try await IOSDeviceToolsProvider.readScreenReaderSpeech(
            since: nil, controller: FakeVoiceOver(enabled: true), reader: reader
        )
        #expect(all.utterances.map(\.text) == ["Settings", "Button", "Double tap to open"])
        #expect(all.utterances.map(\.group) == ["r1", "r1", "r2"])
        #expect(all.utterances.map(\.mark) == [ScreenReaderSpeechMark(1), ScreenReaderSpeechMark(2), ScreenReaderSpeechMark(3)])
        #expect(all.utterances.first?.timestamp == Date(timeIntervalSince1970: 100))
        #expect(all.next == ScreenReaderSpeechMark(3))

        let newer = try await IOSDeviceToolsProvider.readScreenReaderSpeech(
            since: ScreenReaderSpeechMark(2), controller: FakeVoiceOver(enabled: true), reader: reader
        )
        #expect(newer.utterances.map(\.text) == ["Double tap to open"])
        #expect(newer.next == ScreenReaderSpeechMark(3))
    }

    @Test("Utterances carry the origin of their phrases")
    func utteranceOriginMapping() {
        let time = Date(timeIntervalSince1970: 1)
        let utterances = IOSDeviceToolsProvider.utterances([
            .init(text: "a", time: time, mark: 1, request: 1, origin: .element),
            .init(text: "b", time: time, mark: 2, request: 2, origin: .announcement),
            .init(text: "c", time: time, mark: 3, request: 3, origin: .system),
        ])
        #expect(utterances.map(\.origin) == [.element, .announcement, .system])
    }

    @Test("Reading speech with VoiceOver off is empty, keeps the mark and opens no reader")
    func speechWithVoiceOverOff() async throws {
        let reader = FakeSpeechReader()
        let payload = try await IOSDeviceToolsProvider.readScreenReaderSpeech(
            since: ScreenReaderSpeechMark(7), controller: FakeVoiceOver(enabled: false), reader: reader
        )
        #expect(payload.utterances.isEmpty)
        #expect(payload.next == ScreenReaderSpeechMark(7))
        let fresh = try await IOSDeviceToolsProvider.readScreenReaderSpeech(
            since: nil, controller: FakeVoiceOver(enabled: false), reader: reader
        )
        #expect(fresh.next == ScreenReaderSpeechMark(0))
        #expect(reader.starts == 0)
    }

    @Test("Announcements map to application announcements with the reader's marks and time")
    func announcementsMapping() async throws {
        let reader = FakeSpeechReader()
        reader.announce("saved")
        reader.announce("sent")
        let all = try await IOSDeviceToolsProvider.readApplicationAnnouncements(
            since: nil, controller: FakeVoiceOver(enabled: true), reader: reader
        )
        #expect(all.announcements.map(\.text) == ["saved", "sent"])
        #expect(all.announcements.allSatisfy { $0.kind == .announcement && $0.priority == nil })
        #expect(all.announcements.map(\.mark) == [ScreenReaderSpeechMark(1), ScreenReaderSpeechMark(2)])
        #expect(all.announcements.first?.timestamp == Date(timeIntervalSince1970: 200))
        #expect(all.next == ScreenReaderSpeechMark(2))
        let newer = try await IOSDeviceToolsProvider.readApplicationAnnouncements(
            since: ScreenReaderSpeechMark(1), controller: FakeVoiceOver(enabled: true), reader: reader
        )
        #expect(newer.announcements.map(\.text) == ["sent"])
    }

    @Test("Reading announcements with VoiceOver off is empty, keeps the mark and opens no reader")
    func announcementsWithVoiceOverOff() async throws {
        let reader = FakeSpeechReader()
        reader.announce("saved")
        let payload = try await IOSDeviceToolsProvider.readApplicationAnnouncements(
            since: ScreenReaderSpeechMark(7), controller: FakeVoiceOver(enabled: false), reader: reader
        )
        #expect(payload.announcements.isEmpty)
        #expect(payload.next == ScreenReaderSpeechMark(7))
        let fresh = try await IOSDeviceToolsProvider.readApplicationAnnouncements(
            since: nil, controller: FakeVoiceOver(enabled: false), reader: reader
        )
        #expect(fresh.next == ScreenReaderSpeechMark(0))
        #expect(reader.starts == 0)
    }

    @Test("Reading the cursor: nil with VoiceOver off or none seen; else the last one")
    func cursorRead() async throws {
        let seen = cursor(20, 100, 360, 40)
        let off = try await IOSDeviceToolsProvider.readScreenReaderCursor(
            controller: FakeVoiceOver(enabled: false), reader: FakeSpeechReader(cursor: seen)
        )
        #expect(off == nil)
        let none = try await IOSDeviceToolsProvider.readScreenReaderCursor(
            controller: FakeVoiceOver(enabled: true), reader: FakeSpeechReader()
        )
        #expect(none == nil)
        let read = try await IOSDeviceToolsProvider.readScreenReaderCursor(
            controller: FakeVoiceOver(enabled: true), reader: FakeSpeechReader(cursor: seen)
        )
        #expect(read == seen)
        let mapped = IOSDeviceToolsProvider.cursor(try #require(read), in: try tree())
        #expect(mapped.elementID == "e3")
        #expect(mapped.rotor == nil)
    }

    @Test("A reader that cannot open fails the reads with capability_unavailable and a reason; format unknown is told apart")
    func readFailuresNameTheReason() async throws {
        for (failure, reason) in [
            (IOSDeviceVoiceOverSpeechFailure(.votNotRunning), "voiceover_not_running"),
            (IOSDeviceVoiceOverSpeechFailure(.streamFailed("x")), "voiceover_log_stream_failed"),
            (IOSDeviceVoiceOverSpeechFailure(.formatUnknown), "voiceover_log_format_unknown"),
        ] {
            let reader = FakeSpeechReader(startFailure: failure)
            do {
                _ = try await IOSDeviceToolsProvider.readScreenReaderCursor(
                    controller: FakeVoiceOver(enabled: true), reader: reader
                )
                Issue.record("Expected capability_unavailable")
            } catch let error as TrailError {
                #expect(error.code == .capabilityUnavailable)
                #expect(error.details.contains { $0.key == "reason" && $0.value == reason })
                #expect(error.details.contains { $0.key == "operation" && $0.value == ScreenReaderOperation.cursorRead })
            }
            do {
                _ = try await IOSDeviceToolsProvider.readScreenReaderSpeech(
                    since: nil, controller: FakeVoiceOver(enabled: true), reader: reader
                )
                Issue.record("Expected capability_unavailable")
            } catch let error as TrailError {
                #expect(error.details.contains { $0.key == "reason" && $0.value == reason })
                #expect(error.details.contains { $0.key == "operation" && $0.value == ScreenReaderOperation.speechRead })
            }
        }
    }

    @Test("The change signal is the reader's; with VoiceOver off there is nothing to follow")
    func speechChangesSignal() async throws {
        let reader = FakeSpeechReader()
        let stream = try await IOSDeviceToolsProvider.speechChanges(controller: FakeVoiceOver(enabled: true), reader: reader)
        reader.say(["Hi"], request: 1)
        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        do {
            _ = try await IOSDeviceToolsProvider.speechChanges(controller: FakeVoiceOver(enabled: false), reader: reader)
            Issue.record("Expected capability_unavailable")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
        }
    }

    @Test("Point cursorMove on iOS 26 is refused with the explanation before any device read or send")
    func pointMoveRefusedOnIOS26WithoutDeviceRead() async throws {
        let voiceOver = FakeVoiceOver(enabled: true)
        let sender = FakeMultiTouchSender()
        do {
            _ = try await IOSDeviceToolsProvider.moveScreenReaderCursor(
                to: .point(try NormalizedPoint(x: 0.5, y: 0.5)),
                controller: voiceOver,
                touchSender: sender,
                voiceOverReadsHostTouch: false,
                reader: FakeSpeechReader(),
                pause: { _ in }
            )
            Issue.record("Expected physical_unsupported")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.message.hasPrefix("iOS 26 does not let the host focus a point with VoiceOver on"))
            #expect(error.message.contains("screen-reader do next/previous (or first/last)"))
            #expect(error.details.contains { $0.key == "reason" && $0.value == "physical_unsupported" })
            #expect(error.details.contains { $0.key == "operation" && $0.value == ScreenReaderOperation.cursorMove })
        }
        #expect(voiceOver.calls.isEmpty)
        #expect(sender.sent.isEmpty)
    }

    @Test("moveScreenReaderCursor(to: .point) sends explore tap and returns .gesture with the speech and cursor it caused")
    func moveCursorToPointReturnsGesturePayload() async throws {
        let voiceOver = FakeVoiceOver(enabled: true)
        let sender = FakeMultiTouchSender()
        let point = try NormalizedPoint(x: 0.3, y: 0.6)
        let reader = FakeSpeechReader()
        let speaker = Task {
            // The device speaks after the touch started.
            try await Task.sleep(for: .milliseconds(20))
            reader.focus(cursor(20, 100, 360, 40))
            reader.say(["Row"], request: 1)
        }
        let reading = try await IOSDeviceToolsProvider.moveScreenReaderCursor(
            to: .point(point),
            controller: voiceOver,
            touchSender: sender,
            voiceOverReadsHostTouch: true,
            reader: reader,
            timing: fastTiming,
            pause: { _ in }
        )
        try await speaker.value
        let payload = IOSDeviceToolsProvider.payload(from: viewportReading(reading))
        #expect(payload.path == .gesture)
        #expect(payload.utterances.map(\.text) == ["Row"])
        #expect(payload.cursor?.elementID == nil)
        #expect(payload.cursor?.frame == (try NormalizedRect(x: 0.05, y: 0.125, width: 0.9, height: 0.05)))
        #expect(sender.sent == IOSDeviceVoiceOverGestures.frames(forExplorePoint: point).map(\.contacts))
    }

    @Test("moveScreenReaderCursor(to: .element) stays physical_unsupported")
    func moveCursorToElementIsUnsupported() async throws {
        let voiceOver = FakeVoiceOver(enabled: true)
        let sender = FakeMultiTouchSender()
        do {
            _ = try await IOSDeviceToolsProvider.moveScreenReaderCursor(
                to: .element(id: "e1"),
                controller: voiceOver,
                touchSender: sender,
                voiceOverReadsHostTouch: true,
                reader: FakeSpeechReader(),
                pause: { _ in }
            )
            Issue.record("Expected physical_unsupported")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.details.contains { $0.key == "reason" && $0.value == "physical_unsupported" })
            #expect(error.details.contains { $0.key == "operation" && $0.value == ScreenReaderOperation.cursorMove })
        }
        #expect(sender.sent.isEmpty)
    }

    @Test("Input failures respect containment inside a real Session")
    func inputFailureContainmentInSession() async throws {
        for (inputFailure, expectedCode, expectedRetryable, sparesSession) in [
            (IOSDeviceInputFailure.tunnelLost("link gone"), TrailErrorCode.deviceNotReady, true, false),
            (IOSDeviceInputFailure.timeout("ack timeout"), TrailErrorCode.actionOutcomeUnknown, false, true),
            (IOSDeviceInputFailure.unavailable("hid dropped"), TrailErrorCode.capabilityUnavailable, true, true),
            (IOSDeviceInputFailure.rejected("bad contact"), TrailErrorCode.invalidArgument, false, true),
        ] {
            let harness = try await ScreenReaderSessionHarness.make(voiceOverEnabled: true, inputFailure: inputFailure)
            let provider = IOSDeviceToolsProvider()
            let error: TrailError
            do {
                _ = try await provider.performScreenReaderCommand(.first, for: harness.context)
                Issue.record("Expected TrailError")
                await harness.finish()
                continue
            } catch let caught as TrailError {
                error = caught
            }

            #expect(error.code == expectedCode)
            #expect(error.retryable == expectedRetryable)
            if sparesSession {
                #expect(error.isGenerationIntact)
                #expect(error.sparesSession)
                #expect(await harness.state() == .ready)
            } else {
                #expect(error.isDeviceDisconnection)
                #expect(!error.isGenerationIntact)
                #expect(!error.sparesSession)
                #expect(await harness.state() != .ready)
            }
            await harness.finish()
        }
    }

    @Test("moveScreenReaderCursor(to: .point) spares the Session on timeout and retires it on tunnelLost")
    func cursorMoveContainmentInSession() async throws {
        let point = try NormalizedPoint(x: 0.5, y: 0.5)
        let timeoutHarness = try await ScreenReaderSessionHarness.make(
            voiceOverEnabled: true, inputFailure: .timeout("slow")
        )
        do {
            _ = try await IOSDeviceToolsProvider().moveScreenReaderCursor(to: .point(point), for: timeoutHarness.context)
            Issue.record("Expected actionOutcomeUnknown")
        } catch let error as TrailError {
            #expect(error.code == .actionOutcomeUnknown)
            #expect(error.isGenerationIntact)
            #expect(await timeoutHarness.state() == .ready)
        }
        await timeoutHarness.finish()

        let lostHarness = try await ScreenReaderSessionHarness.make(
            voiceOverEnabled: true, inputFailure: .tunnelLost("cut")
        )
        do {
            _ = try await IOSDeviceToolsProvider().moveScreenReaderCursor(to: .point(point), for: lostHarness.context)
            Issue.record("Expected deviceNotReady")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotReady)
            #expect(error.isDeviceDisconnection)
            #expect(await lostHarness.state() != .ready)
        }
        await lostHarness.finish()
    }
}

private struct ScreenReaderSessionHarness {
    let runtime: RuntimeCoordinator
    let handle: SessionHandle
    let deviceID: DeviceID

    var context: ToolSessionContext { ToolSessionContext(access: handle.access) }

    static func make(voiceOverEnabled: Bool, inputFailure: IOSDeviceInputFailure?) async throws -> ScreenReaderSessionHarness {
        let deviceID = try DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008150-0099")
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .physical,
            name: "iPhone",
            runtime: "iOS 27.2",
            observedState: .started,
            bootIdentity: "boot-vo",
            physicalConnection: PhysicalDeviceConnection(
                transports: [.usb],
                activeTransport: .usb,
                hardwareModel: "iPhone18,1"
            ),
            observedMonotonicNanoseconds: 1
        )
        let adapter = ScreenReaderSessionAdapter(
            device: device,
            voiceOverEnabled: voiceOverEnabled,
            inputFailure: inputFailure
        )
        let runtime = try RuntimeCoordinator(daemonBootID: "daemon-vo-test", adapters: [adapter])
        var generations = runtime.sessionGenerations(deviceID: deviceID).makeAsyncIterator()
        let handle = try await runtime.openSession(
            deviceID: deviceID,
            owner: try SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "vo-test",
                operation: "vo.test",
                correlationID: "correlation-vo-test"
            )
        )
        guard case .ready? = await generations.next() else {
            throw TrailError(code: .internal, message: "The Session generation was not announced.")
        }
        return ScreenReaderSessionHarness(runtime: runtime, handle: handle, deviceID: deviceID)
    }

    func state() async -> SessionLifecycleState? {
        await runtime.sessionSnapshots().first { $0.deviceID == deviceID }?.state
    }

    func finish() async {
        await handle.close()
        _ = await runtime.shutdown()
    }
}

private struct ScreenReaderSessionAdapter: SessionAdapter {
    let device: DeviceDescriptor
    let voiceOverEnabled: Bool
    let inputFailure: IOSDeviceInputFailure?

    var adapterID: String { "vo-ios-device" }
    var namespace: DeviceNamespace { .iOSDevice }

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Unknown device.")
        }
        return device
    }

    func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        var script = FakeIOSDeviceState.Script()
        script.voiceOver = voiceOverEnabled
        script.inputFailure = inputFailure
        return ScreenReaderSessionConnection(state: FakeIOSDeviceState(script))
    }

    func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}

private struct ScreenReaderSessionConnection: DeviceRestoring, IOSDeviceStateToolsConnection {
    let state: FakeIOSDeviceState

    func ping() async throws {}
    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
    func restore(_ entry: DeviceRestoreEntry) async throws {}

    func deviceServices() throws -> any IOSDeviceServices { try state.deviceServices() }
    func locationServices() throws -> any IOSDeviceLocationServices { try state.locationServices() }
    func clipboardServices() throws -> any IOSDeviceClipboardServices { try state.clipboardServices() }
    func configurationServices() throws -> any IOSDeviceConfigurationServices { try state.configurationServices() }
    func performanceServices() throws -> any IOSDevicePerformanceServices { try state.performanceServices() }
    func sendTouchContacts(_ contacts: [IOSDeviceTouchContact]) async throws {
        try await state.sendTouchContacts(contacts)
    }
    func sendKeyChord(_ usages: [UInt16]) async throws {
        try await state.sendKeyChord(usages)
    }
    var voiceOverReadsHostTouch: Bool { state.voiceOverReadsHostTouch }
    var offeredServices: [String] { state.offeredServices }
}
