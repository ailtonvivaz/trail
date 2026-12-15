import Foundation

/// One caption of a video: what the screen reader said, from `start` to `end` nanoseconds of the
/// video.
public struct ScreenVideoCaption: Codable, Sendable, Hashable {
    public let text: String
    public let start: UInt64
    public let end: UInt64

    public init(text: String, start: UInt64, end: UInt64) {
        self.text = text
        self.start = start
        self.end = end
    }
}

/// The captions of a video, from the speech its timeline kept. One rule for every export.
///
/// - The phrases of one piece of feedback (the same `group`, said one after the other) are one
///   caption, joined with ", " as the reader's own caption panel shows them.
/// - A caption runs from when the voice began it to when the voice stopped it. Where the device
///   does not tell the end, it runs until the next caption or for as long as the phrase takes to
///   say at the normal rate, whichever comes first.
/// - Captions never overlap (a subtitle track shows one at a time): one that would run into the
///   next ends where the next begins. Nothing runs past the video's end.
public enum ScreenVideoCaptions {
    /// How long the normal speech rate takes per character, for a phrase whose end the device does
    /// not tell (the pace Trail's Android speech engine keeps).
    public static let estimatedNanosecondsPerCharacter: UInt64 = 65_000_000
    /// The shortest estimated caption, so a short word stays readable.
    public static let minimumEstimatedNanoseconds: UInt64 = 1_000_000_000

    public static func captions(from events: [ScreenVideoEvent], duration: UInt64) -> [ScreenVideoCaption] {
        struct Piece {
            var texts: [String]
            let group: String?
            let start: UInt64
            var end: UInt64?
        }
        var pieces: [Piece] = []
        let spoken = events
            .compactMap { event -> (t: UInt64, speech: ScreenVideoSpeech)? in
                guard event.kind == .speech, let speech = event.speech else { return nil }
                return (event.t, speech)
            }
            .enumerated()
            .sorted { ($0.element.t, $0.offset) < ($1.element.t, $1.offset) }
            .map(\.element)
        for (t, speech) in spoken {
            let text = speech.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, t < duration else { continue }
            if let group = speech.group, var last = pieces.last, last.group == group {
                last.texts.append(text)
                if let end = speech.endT { last.end = max(last.end ?? end, end) }
                pieces[pieces.count - 1] = last
            } else {
                pieces.append(Piece(texts: [text], group: speech.group, start: t, end: speech.endT))
            }
        }
        var captions: [ScreenVideoCaption] = []
        for (index, piece) in pieces.enumerated() {
            let text = piece.texts.joined(separator: ", ")
            let next = index + 1 < pieces.count ? pieces[index + 1].start : nil
            var end = piece.end ?? estimatedEnd(start: piece.start, characters: text.count)
            if let next { end = min(end, next) }
            end = min(end, duration)
            guard end > piece.start else { continue }
            captions.append(ScreenVideoCaption(text: text, start: piece.start, end: end))
        }
        return captions
    }

    private static func estimatedEnd(start: UInt64, characters: Int) -> UInt64 {
        let estimate = max(minimumEstimatedNanoseconds, UInt64(characters) * estimatedNanosecondsPerCharacter)
        return start + estimate
    }
}
