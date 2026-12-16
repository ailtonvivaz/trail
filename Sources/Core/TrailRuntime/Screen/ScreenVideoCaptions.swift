import Foundation

/// One caption of a video: what the screen reader said, from `start` to `end` nanoseconds of the
/// video.
public struct ScreenVideoCaption: Codable, Sendable, Hashable {
    public let text: String
    public let start: UInt64
    public let end: UInt64
    /// When the voice would have said the whole text, when that is past `end`: the reader cut it
    /// short, or something else took its place. nil when the whole text was said by `end`.
    public let wholeEnd: UInt64?

    public init(text: String, start: UInt64, end: UInt64, wholeEnd: UInt64? = nil) {
        self.text = text
        self.start = start
        self.end = end
        self.wholeEnd = wholeEnd
    }
}

/// The captions of a video, from the speech its timeline kept. One rule for every export.
///
/// - The phrases of one piece of feedback (the same `group`, said one after the other) are one
///   caption, joined with ", " as the reader's own caption panel shows them, or with a space after
///   one that already ends in a pause ("mais." and "Botão" are "mais. Botão").
/// - A caption runs from when the voice began it to when the voice stopped it. Where the device
///   does not tell the end, it runs until the next caption or for as long as the phrase takes to
///   say at the normal rate, whichever comes first.
/// - Captions never overlap (a subtitle track shows one at a time): one that would run into the
///   next ends where the next begins. Nothing runs past the video's end.
/// - A caption cut short also says when its whole text would have ended (`wholeEnd`), at the pace
///   the same voice kept in the longest phrase it said to its end, so what is drawn can follow the voice
///   and leave out what it never reached.
public enum ScreenVideoCaptions {
    /// How long the normal speech rate takes per character, for a phrase whose end the device does
    /// not tell (the pace Trail's Android speech engine keeps).
    public static let estimatedNanosecondsPerCharacter: UInt64 = 65_000_000
    /// The shortest estimated caption, so a short word stays readable.
    public static let minimumEstimatedNanoseconds: UInt64 = 1_000_000_000

    public static func captions(from events: [ScreenVideoEvent], duration: UInt64) -> [ScreenVideoCaption] {
        struct Piece {
            var text: String
            let group: String?
            let start: UInt64
            var end: UInt64?
            /// The phrases the voice began together, last: the reader times them as one.
            var run: Run
        }
        var pieces: [Piece] = []
        var pace = Pace()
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
                last.text = joined(last.text, text)
                if let end = speech.endT { last.end = max(last.end ?? end, end) }
                if last.run.start == t {
                    last.run.characters += text.count
                } else {
                    pace.add(last.run)
                    last.run = Run(start: t, end: speech.endT, characters: text.count, interrupted: speech.interrupted)
                }
                pieces[pieces.count - 1] = last
            } else {
                if let last = pieces.last { pace.add(last.run) }
                pieces.append(Piece(
                    text: text,
                    group: speech.group,
                    start: t,
                    end: speech.endT,
                    run: Run(start: t, end: speech.endT, characters: text.count, interrupted: speech.interrupted)
                ))
            }
        }
        if let last = pieces.last { pace.add(last.run) }
        var captions: [ScreenVideoCaption] = []
        for (index, piece) in pieces.enumerated() {
            let next = index + 1 < pieces.count ? pieces[index + 1].start : nil
            // An end before the last phrase began is an earlier phrase's: the last one's was not told.
            let told = piece.end.flatMap { $0 >= piece.run.start ? $0 : nil }
                ?? estimatedEnd(start: piece.run.start, characters: piece.run.characters)
            let whole = piece.run.interrupted == true ? max(told, piece.run.start + pace.length(of: piece.run.characters)) : told
            let end = min(told, next ?? told, duration)
            guard end > piece.start else { continue }
            captions.append(ScreenVideoCaption(
                text: piece.text, start: piece.start, end: end, wholeEnd: whole > end ? whole : nil
            ))
        }
        return captions
    }

    /// Phrases the voice began at once, timed as one by the reader.
    private struct Run {
        let start: UInt64
        let end: UInt64?
        var characters: Int
        let interrupted: Bool?
    }

    /// How long this video's voice takes per character, from the longest phrase it said to its end: a
    /// short one is mostly the silence around it, which would make a long one seem slower than it is.
    private struct Pace {
        private var longest: (characters: Int, nanoseconds: UInt64)?

        mutating func add(_ run: Run) {
            guard run.interrupted == false, let end = run.end, end > run.start, run.characters > longest?.characters ?? 0 else { return }
            longest = (run.characters, end - run.start)
        }

        /// The estimate of the normal rate when the voice said nothing to its end.
        func length(of count: Int) -> UInt64 {
            guard let longest else { return UInt64(count) * estimatedNanosecondsPerCharacter }
            return UInt64(Double(longest.nanoseconds) / Double(longest.characters) * Double(count))
        }
    }

    private static let pauses: Set<Character> = [".", ",", ";", ":", "!", "?", "…", "。", "、", "，", "；", "：", "！", "？"]

    private static func joined(_ text: String, _ next: String) -> String {
        text.last.map(pauses.contains) == true ? "\(text) \(next)" : "\(text), \(next)"
    }

    private static func estimatedEnd(start: UInt64, characters: Int) -> UInt64 {
        let estimate = max(minimumEstimatedNanoseconds, UInt64(characters) * estimatedNanosecondsPerCharacter)
        return start + estimate
    }
}
