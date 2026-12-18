import Testing
@testable import TrailRuntime

@Suite("Screen video captions")
struct ScreenVideoCaptionsTests {
    private static let second: UInt64 = 1_000_000_000

    private static func said(
        _ text: String,
        at t: UInt64,
        until end: UInt64? = nil,
        cut: Bool? = nil,
        group: String? = nil
    ) -> ScreenVideoEvent {
        ScreenVideoEvent(t: t, kind: .speech, speech: ScreenVideoSpeech(text: text, endT: end, interrupted: cut, group: group))
    }

    private static func captions(_ events: [ScreenVideoEvent], duration: UInt64 = 60 * second) -> [ScreenVideoCaption] {
        ScreenVideoCaptions.captions(from: events, duration: duration)
    }

    @Test("a phrase runs from when the voice began it to when the voice stopped it")
    func toldTiming() {
        #expect(Self.captions([Self.said("Settings", at: 200_000_000, until: 900_000_000)]) == [
            ScreenVideoCaption(text: "Settings", start: 200_000_000, end: 900_000_000),
        ])
    }

    @Test("the phrases of one piece of feedback are one caption, joined as the reader's panel shows them")
    func grouped() {
        let captions = Self.captions([
            Self.said("OK", at: Self.second, until: 2 * Self.second, group: "r1"),
            Self.said("Button", at: Self.second, until: 2 * Self.second, group: "r1"),
            Self.said("Cancel", at: 3 * Self.second, until: 4 * Self.second, group: "r2"),
        ])
        #expect(captions == [
            ScreenVideoCaption(text: "OK, Button", start: Self.second, end: 2 * Self.second),
            ScreenVideoCaption(text: "Cancel", start: 3 * Self.second, end: 4 * Self.second),
        ])
    }

    @Test("without a told end, a caption runs until the next one or its estimated length")
    func untoldEnd() {
        let captions = Self.captions([
            Self.said("A long sentence that takes a while to say", at: 0),
            Self.said("Next", at: Self.second),
            Self.said("Hi", at: 10 * Self.second),
        ])
        #expect(captions == [
            ScreenVideoCaption(
                text: "A long sentence that takes a while to say", start: 0, end: Self.second,
                wholeEnd: 41 * ScreenVideoCaptions.estimatedNanosecondsPerCharacter
            ),
            ScreenVideoCaption(text: "Next", start: Self.second, end: 2 * Self.second),
            ScreenVideoCaption(text: "Hi", start: 10 * Self.second, end: 11 * Self.second),
        ])
    }

    @Test("captions never overlap and never run past the video's end")
    func clamped() {
        let captions = Self.captions(
            [
                Self.said("First", at: 0, until: 3 * Self.second),
                Self.said("Second", at: 2 * Self.second, until: 6 * Self.second),
                Self.said("After the end", at: 6 * Self.second),
            ],
            duration: 5 * Self.second
        )
        #expect(captions == [
            ScreenVideoCaption(text: "First", start: 0, end: 2 * Self.second, wholeEnd: 3 * Self.second),
            ScreenVideoCaption(text: "Second", start: 2 * Self.second, end: 5 * Self.second, wholeEnd: 6 * Self.second),
        ])
    }

    @Test("a phrase that ends in a pause is followed by a space, not by another comma")
    func joinedAfterPause() {
        let captions = Self.captions([
            Self.said("Sign in to see more.", at: 0, until: Self.second, group: "r1"),
            Self.said("Button", at: 0, until: Self.second, group: "r1"),
        ])
        #expect(captions.map(\.text) == ["Sign in to see more. Button"])
    }

    @Test("a phrase cut short ends at the cut and tells its whole length, at the pace of the longest one said to its end")
    func cutShort() {
        let captions = Self.captions([
            // 10 characters in one second, timed together.
            Self.said("12345", at: 0, until: Self.second, cut: false, group: "r1"),
            Self.said("67890", at: 0, until: Self.second, cut: false, group: "r1"),
            // A short one is slower by the silence around it, and is not the pace.
            Self.said("OK", at: Self.second, until: 2 * Self.second, cut: false, group: "r3"),
            // Cut: its own pace is not counted.
            Self.said("12345678901234567890", at: 2 * Self.second, until: 3 * Self.second, cut: true, group: "r2"),
        ])
        #expect(captions == [
            ScreenVideoCaption(text: "12345, 67890", start: 0, end: Self.second),
            ScreenVideoCaption(text: "OK", start: Self.second, end: 2 * Self.second),
            ScreenVideoCaption(text: "12345678901234567890", start: 2 * Self.second, end: 3 * Self.second, wholeEnd: 4 * Self.second),
        ])
    }

    @Test("a cut in the last of several phrases timed apart measures only that one")
    func cutInLastPhrase() {
        let captions = Self.captions([
            Self.said("1234567890", at: 0, until: Self.second, cut: false, group: "r1"),
            Self.said("1234567890", at: 2 * Self.second, until: 2 * Self.second + 500_000_000, cut: true, group: "r1"),
        ])
        #expect(captions == [ScreenVideoCaption(
            text: "1234567890, 1234567890", start: 0, end: 2 * Self.second + 500_000_000, wholeEnd: 3 * Self.second
        )])
    }

    @Test("a last phrase whose end nobody told keeps the caption on while it is said")
    func lastPhraseUntold() {
        let captions = Self.captions([
            Self.said("Network", at: 0, until: Self.second, cut: false, group: "r1"),
            Self.said("4 of 26", at: 2 * Self.second, group: "r1"),
        ])
        #expect(captions == [ScreenVideoCaption(text: "Network, 4 of 26", start: 0, end: 3 * Self.second)])
    }

    @Test("with nothing said to its end, a cut phrase takes the estimated pace")
    func cutShortEstimated() {
        let captions = Self.captions([
            Self.said("12345678901234567890", at: 0, until: Self.second, cut: true),
        ])
        #expect(captions.map(\.wholeEnd) == [20 * ScreenVideoCaptions.estimatedNanosecondsPerCharacter])
    }

    @Test("blank phrases and events that are not speech make no caption")
    func ignored() {
        let captions = Self.captions([
            Self.said("  ", at: 0, until: Self.second),
            ScreenVideoEvent(t: 0, kind: .action),
        ])
        #expect(captions.isEmpty)
    }
}
