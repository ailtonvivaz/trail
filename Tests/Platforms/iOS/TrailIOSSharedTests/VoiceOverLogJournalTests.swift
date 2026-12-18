import CoreGraphics
import Foundation
import Testing
@testable import TrailIOSShared

/// The platform-neutral journal of the `vot` log, fed directly (no device, no simulator).
@Suite("VoiceOver log journal", .timeLimit(.minutes(1)))
struct VoiceOverLogJournalTests {
    private static let time = Date(timeIntervalSince1970: 1_700_000_000)
    private static let speechLine = "SEND req:[0x7c6d113c60] OutputRequest:\nAction: 'Sound'\nAction: 'Heading'"
    private static let oneSpeech = "SEND req:[0x1] OutputRequest:\nAction: 'Hello'"
    private static let cursorLine = "Will set element: VOTElement 0x7c6c6aa000 { <AXUIElement: 0x7c6ca15740> } Sound "
        + "{{170.66666666666666, 70.666666666666657}, {51.333333333333343, 20.666666666666671}} com.trail.sample.nativeios"
    private static func announcementLine(_ text: String) -> String {
        "VoiceOver Received note: Announcement. Data:{\n    data = \"\(text)\";\n    pid = 1621;\n    processName = \"Sample\";\n    senderPid = 1621;\n}"
    }
    /// The simulator's note carries no `processName`.
    private static func simulatorAnnouncementLine(_ text: String) -> String {
        "VoiceOver Received note: Announcement. Data:{\n    data = \"\(text)\";\n    pid = 812;\n}"
    }

    private func fed(_ lines: [String]) async -> VoiceOverLogJournal {
        let journal = VoiceOverLogJournal(source: "test")
        await journal.ingest(lines.map { VoiceOverLogEntry(message: $0, time: Self.time) })
        await journal.publishHeld()
        return journal
    }

    private func origins(_ lines: [String]) async -> [VoiceOverOrigin] {
        await fed(lines).speech(since: nil).phrases.map(\.origin)
    }

    @Test("two batches become phrases with increasing marks and one request per utterance")
    func speechBatches() async {
        let journal = VoiceOverLogJournal(source: "test")
        await journal.ingest([VoiceOverLogEntry(message: Self.speechLine, time: Self.time)])
        await journal.publishHeld()
        await journal.ingest([VoiceOverLogEntry(
            message: "SEND req:[0x7c6d113c60] OutputRequest:\nAction: 'Button, it's on'", time: Self.time
        )])
        await journal.publishHeld()
        let all = await journal.speech(since: nil)
        #expect(all.phrases == [
            .init(text: "Sound", time: Self.time, mark: 1, request: 1),
            .init(text: "Heading", time: Self.time, mark: 2, request: 1),
            .init(text: "Button, it's on", time: Self.time, mark: 3, request: 2),
        ])
        #expect(all.next == 3)
    }

    @Test("speech after a cursor line is element")
    func originElement() async {
        #expect(await origins([Self.cursorLine, Self.oneSpeech]) == [.element])
    }

    @Test("speech after an announcement note is announcement")
    func originAnnouncement() async {
        #expect(await origins([Self.announcementLine("saved"), Self.oneSpeech]) == [.announcement])
    }

    @Test("a burst of two notes then two speeches is announcement twice")
    func originBurst() async {
        let lines = [Self.announcementLine("a"), Self.announcementLine("b"), Self.oneSpeech, Self.oneSpeech]
        #expect(await origins(lines) == [.announcement, .announcement])
    }

    @Test("speech with neither is system, and a cursor is spent by one speech")
    func originSystem() async {
        #expect(await origins([Self.oneSpeech]) == [.system])
        #expect(await origins([Self.cursorLine, Self.oneSpeech, Self.oneSpeech]) == [.element, .system])
    }

    private func origins(timed lines: [(String, TimeInterval)]) async -> [VoiceOverOrigin] {
        let journal = VoiceOverLogJournal(source: "test")
        await journal.ingest(lines.map { VoiceOverLogEntry(message: $0.0, time: Self.time.addingTimeInterval($0.1)) })
        await journal.publishHeld()
        return await journal.speech(since: nil).phrases.map(\.origin)
    }

    @Test("speech logged just before its cursor line is element too (VoiceOver logs them in either order)")
    func originElementSpeechFirst() async {
        #expect(await origins(timed: [(Self.speechLine, 0), (Self.cursorLine, 0.001)]) == [.element, .element])
    }

    @Test("a speech with no cursor yet is held from readers until its cursor comes, so its origin never changes once read")
    func heldUntilCursor() async {
        let journal = VoiceOverLogJournal(source: "test")
        await journal.ingest([VoiceOverLogEntry(message: Self.oneSpeech, time: Self.time)])
        #expect(await journal.speech(since: nil).phrases.isEmpty)
        #expect(await journal.speech(since: nil).next == 0)
        await journal.ingest([VoiceOverLogEntry(message: Self.cursorLine, time: Self.time.addingTimeInterval(0.01))])
        #expect(await journal.speech(since: nil).phrases.map(\.origin) == [.element])
    }

    @Test("a held speech with no cursor is published as the reader's own after the window, without another line")
    func heldSettlesByDeadline() async throws {
        let journal = VoiceOverLogJournal(source: "test")
        let changes = await journal.changes()
        await journal.ingest([VoiceOverLogEntry(message: Self.oneSpeech, time: Self.time)])
        // The deadline signals when it publishes the held speech; no other line arrives to settle it.
        for await _ in changes {
            if await !journal.speech(since: nil).phrases.isEmpty { break }
        }
        #expect(await journal.speech(since: nil).phrases.map(\.origin) == [.system])
    }

    @Test("an announcement note whose speech never came does not label later speech")
    func staleNoteExpires() async {
        #expect(await origins(timed: [(Self.announcementLine("lost"), 0), (Self.oneSpeech, 5)]) == [.system])
    }

    @Test("an announcement takes a pending cursor's turn away: later system speech is not the element's")
    func announcementClearsPendingCursor() async {
        let lines: [(String, TimeInterval)] = [
            (Self.cursorLine, 0), (Self.announcementLine("x"), 0.1), (Self.oneSpeech, 0.12), (Self.oneSpeech, 0.5),
        ]
        #expect(await origins(timed: lines) == [.announcement, .system])
    }

    @Test("a touch's cursor line comes ~0.5 s before its speech and still makes it an element's")
    func originTouchCursorFirst() async {
        #expect(await origins(timed: [(Self.cursorLine, 0), (Self.oneSpeech, 0.53)]) == [.element])
    }

    @Test("a cursor line far from the speech does not make it an element's")
    func originFarCursorIsSystem() async {
        #expect(await origins(timed: [(Self.cursorLine, 0), (Self.oneSpeech, 1.5)]) == [.system])
        #expect(await origins(timed: [(Self.oneSpeech, 0), (Self.cursorLine, 0.2)]) == [.system])
        // A cursor left over from long ago is not spent by a later speech, and the next focus pairs as usual.
        #expect(await origins(timed: [
            (Self.cursorLine, 0), (Self.oneSpeech, 1.5), (Self.oneSpeech, 2.5), (Self.cursorLine, 2.51),
        ]) == [.system, .element])
    }

    @Test("cursor then announcement then speech is announcement")
    func originAnnouncementWinsOverCursor() async {
        #expect(await origins([Self.cursorLine, Self.announcementLine("x"), Self.oneSpeech]) == [.announcement])
    }

    @Test("the cursor comes from a Will set element line and is not speech")
    func cursorFromWillSetElement() async {
        let journal = await fed([Self.cursorLine])
        #expect(await journal.cursor() == .init(
            label: "Sound",
            frame: CGRect(x: 170.66666666666666, y: 70.666666666666657, width: 51.333333333333343, height: 20.666666666666671),
            bundleID: "com.trail.sample.nativeios",
            time: Self.time
        ))
        #expect(await journal.speech(since: nil).phrases.isEmpty)
    }

    @Test("speech(since:) pages by mark and never lowers a mark from the future")
    func paging() async {
        let journal = await fed([Self.speechLine])
        let afterFirst = await journal.speech(since: 1)
        #expect(afterFirst.phrases.map(\.text) == ["Heading"])
        #expect(afterFirst.next == 2)
        let caughtUp = await journal.speech(since: afterFirst.next)
        #expect(caughtUp.phrases.isEmpty)
        #expect(caughtUp.next == 2)
        let ahead = await journal.speech(since: 9)
        #expect(ahead.phrases.isEmpty)
        #expect(ahead.next == 9)
    }

    @Test("announcements get their own marks and ring, apart from speech; a note without processName is read")
    func announcementBatches() async {
        let journal = await fed([
            Self.announcementLine("saved"), Self.speechLine, Self.simulatorAnnouncementLine("sent"),
        ])
        let all = await journal.announcements(since: nil)
        #expect(all.items == [
            .init(text: "saved", time: Self.time, mark: 1, pid: 1621, processName: "Sample"),
            .init(text: "sent", time: Self.time, mark: 2, pid: 812, processName: nil),
        ])
        #expect(all.next == 2)
        let speech = await journal.speech(since: nil)
        #expect(speech.phrases.map(\.text) == ["Sound", "Heading"])
        #expect(speech.next == 2)
        let afterFirst = await journal.announcements(since: 1)
        #expect(afterFirst.items.map(\.text) == ["sent"])
        let ahead = await journal.announcements(since: 9)
        #expect(ahead.items.isEmpty)
        #expect(ahead.next == 9)
    }

    @Test("the announcement ring keeps the last 256")
    func announcementRing() async {
        let journal = await fed((1...300).map { Self.announcementLine("a\($0)") })
        let all = await journal.announcements(since: nil)
        #expect(all.next == 300)
        #expect(all.items.count == 256)
        #expect(all.items.first?.mark == 45)
        #expect(all.items.last?.text == "a300")
    }

    private static let started = runItem("DOLEpZ")
    private static func runItem(_ id: String) -> String {
        "Run Item => Utterance [ id: \(id), voice: <nil>, priority: 0, behavior: stop, isoBehavior: replace]"
    }
    private static func completed(_ id: String) -> String { "Completed utterance with id \(id)" }
    private static func stopped(cut: Bool) -> String {
        "Stopping audio queue, canceling \(cut ? 1 : 0) pending buffers"
    }

    private func timed(_ lines: [(String, TimeInterval)]) async -> [VoiceOverPhrase] {
        let journal = VoiceOverLogJournal(source: "test")
        await journal.ingest(lines.map { VoiceOverLogEntry(message: $0.0, time: Self.time + $0.1) })
        await journal.publishHeld()
        return await journal.speech(since: nil).phrases
    }

    @Test("a request said to its end gets when the voice began and ended, on every phrase")
    func requestSpokenToTheEnd() async {
        let phrases = await timed([
            (Self.speechLine, 0), (Self.started, 0.169), (Self.stopped(cut: false), 0.8),
        ])
        #expect(phrases == [
            .init(text: "Sound", time: Self.time, mark: 1, request: 1,
                  startedAt: Self.time + 0.169, endedAt: Self.time + 0.8, interrupted: false),
            .init(text: "Heading", time: Self.time, mark: 2, request: 1,
                  startedAt: Self.time + 0.169, endedAt: Self.time + 0.8, interrupted: false),
        ])
    }

    @Test("a request said to its end ends where the voice completed it, not at the next one")
    func requestCompleted() async {
        let phrases = await timed([
            (Self.oneSpeech, 0), (Self.runItem("aaa"), 0.1), (Self.completed("aaa"), 1.5),
            ("SEND req:[0x2] OutputRequest:\nAction: 'Next'", 9), (Self.runItem("bbb"), 9.1),
        ])
        #expect(phrases.map(\.startedAt) == [Self.time + 0.1, Self.time + 9.1])
        #expect(phrases.map(\.endedAt) == [Self.time + 1.5, nil])
        #expect(phrases.map(\.interrupted) == [false, nil])
    }

    @Test("a cut request stays cut when the voice completes it after, even past the next one's start")
    func cutRequestCompletedLate() async {
        let phrases = await timed([
            (Self.oneSpeech, 0), (Self.runItem("aaa"), 0.1), (Self.stopped(cut: true), 0.5),
            ("SEND req:[0x2] OutputRequest:\nAction: 'Next'", 0.51), (Self.runItem("bbb"), 0.52),
            (Self.completed("aaa"), 0.53), (Self.completed("bbb"), 2),
        ])
        #expect(phrases.map(\.endedAt) == [Self.time + 0.5, Self.time + 2])
        #expect(phrases.map(\.interrupted) == [true, false])
    }

    @Test("a request cut short by the next one is interrupted where the voice stopped")
    func requestCutShort() async {
        let phrases = await timed([
            (Self.oneSpeech, 0), (Self.started, 0.17), (Self.stopped(cut: true), 0.227),
            ("SEND req:[0x2] OutputRequest:\nAction: 'Next'", 0.24), (Self.started, 0.245),
        ])
        #expect(phrases.map(\.interrupted) == [true, nil])
        #expect(phrases.map(\.endedAt) == [Self.time + 0.227, nil])
        #expect(phrases.map(\.startedAt) == [Self.time + 0.17, Self.time + 0.245])
    }

    @Test("a request replaced before the voice began is interrupted and never started")
    func requestReplacedBeforeItBegan() async {
        let phrases = await timed([
            (Self.oneSpeech, 0), ("SEND req:[0x2] OutputRequest:\nAction: 'Next'", 0.01),
            (Self.started, 0.02), (Self.stopped(cut: false), 0.3),
        ])
        #expect(phrases.map(\.startedAt) == [nil, Self.time + 0.02])
        #expect(phrases.map(\.interrupted) == [true, false])
        #expect(phrases.map(\.endedAt) == [nil, Self.time + 0.3])
    }

    @Test("a voice that begins while another is speaking cuts it there")
    func voiceBeginsOverAnother() async {
        let phrases = await timed([
            (Self.oneSpeech, 0), (Self.started, 0.1),
            ("SEND req:[0x2] OutputRequest:\nAction: 'Next'", 0.2), (Self.started, 0.21), (Self.stopped(cut: false), 0.5),
        ])
        #expect(phrases.map(\.startedAt) == [Self.time + 0.1, Self.time + 0.21])
        #expect(phrases.map(\.endedAt) == [Self.time + 0.21, Self.time + 0.5])
        #expect(phrases.map(\.interrupted) == [true, false])
    }

    @Test("a stop with no voice running, and a start with no request waiting, change nothing")
    func strayQueueLines() async {
        let phrases = await timed([
            (Self.stopped(cut: false), 0), (Self.started, 0.01), (Self.oneSpeech, 0.02),
        ])
        #expect(phrases == [.init(text: "Hello", time: Self.time + 0.02, mark: 1, request: 1)])
    }

    @Test("the voice timing reaches the utterance")
    func timingInUtterance() async {
        let phrase = await timed([(Self.oneSpeech, 0), (Self.started, 0.1), (Self.stopped(cut: true), 0.2)])[0]
        let utterance = phrase.screenReaderUtterance
        #expect(utterance.startedAt == Self.time + 0.1)
        #expect(utterance.endedAt == Self.time + 0.2)
        #expect(utterance.interrupted == true)
        #expect(utterance.isSettled)
    }

    @Test("the phrase ring keeps the last 512")
    func phraseRing() async {
        let journal = await fed((1...600).map { "SEND req:[0x1] OutputRequest:\nAction: 'p\($0)'" })
        let all = await journal.speech(since: nil)
        #expect(all.next == 600)
        #expect(all.phrases.count == 512)
        #expect(all.phrases.first?.mark == 89)
        #expect(all.phrases.last?.text == "p600")
    }

    @Test("twenty unrecognized lines before any recognized one make the format unknown")
    func formatUnknown() async {
        let journal = await fed(Array(repeating: "SEND req:[0x1] OutputRequest:", count: 20))
        #expect(await journal.isFormatUnknown)
        // Nothing more is journaled once the format is unknown.
        await journal.ingest([VoiceOverLogEntry(message: Self.speechLine, time: Self.time)])
        await journal.publishHeld()
        #expect(await journal.speech(since: nil).phrases.isEmpty)
    }

    @Test("unrecognized lines after a recognized one do not make the format unknown")
    func recognizedFirstKeepsFormat() async {
        let journal = await fed([Self.speechLine] + Array(repeating: "SEND req:[0x1] OutputRequest:", count: 30))
        #expect(await !journal.isFormatUnknown)
        #expect(await journal.speech(since: nil).phrases.count == 2)
    }

    @Test("a batch that changed something signals once; the source ending signals; finish ends the stream")
    func signals() async {
        let journal = VoiceOverLogJournal(source: "test")
        let changes = await journal.changes()
        var iterator = changes.makeAsyncIterator()
        await journal.ingest([
            VoiceOverLogEntry(message: Self.speechLine, time: Self.time),
            VoiceOverLogEntry(message: Self.cursorLine, time: Self.time),
        ])
        await journal.publishHeld()
        #expect(await iterator.next() != nil)
        await journal.sourceEnded()
        #expect(await iterator.next() != nil)
        await journal.finish()
        #expect(await iterator.next() == nil)
    }

    @Test("receipt wait returns the phrases once VoiceOver is quiet")
    func receiptWait() async throws {
        let journal = VoiceOverLogJournal(source: "test")
        let signals = await journal.changes()
        let since = await journal.speech(since: nil).next
        async let waited = VoiceOverReceiptWait.awaitSpeech(
            since: since, wait: .seconds(5), quiet: .milliseconds(50), reader: journal, signals: signals
        )
        await journal.ingest([VoiceOverLogEntry(message: Self.speechLine, time: Self.time)])
        await journal.publishHeld()
        #expect(try await waited.map(\.text) == ["Sound", "Heading"])
    }
}
