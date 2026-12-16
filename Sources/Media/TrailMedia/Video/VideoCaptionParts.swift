import CoreText
import Foundation

/// Splits a caption that does not fit the strip's lines into captions shown one after the other, so
/// the whole text is read and nothing is cut.
///
/// - As few parts as fit, broken between words: at a pause in the text when one is near, and with
///   parts of a similar length, so the last one is not a stray word.
/// - The parts share the caption's time by their number of characters: the reader tells when a
///   phrase began and ended, not each word. The last ends where the voice did.
/// - A caption cut short is spread over the time its whole text would have taken (`wholeEnd`) and
///   ends at the cut: the parts the voice never reached are left out.
enum VideoCaptionParts {
    /// A part the voice only just reached before the cut would flash; the one before it stays.
    static let shortestCutPart = 0.25

    static func parts(of caption: VideoCaption, layout: VideoCaptionStrips.Layout) -> [VideoCaption] {
        guard layout.hasRoom else { return [caption] }
        let texts = split(caption.text, layout: layout)
        guard texts.count > 1 else {
            return texts.map { VideoCaption(text: $0, start: caption.start, end: caption.end) }
        }
        let total = Double(texts.reduce(0) { $0 + $1.count })
        let whole = max(caption.end, caption.wholeEnd ?? caption.end)
        var said = 0
        let starts = texts.map { text -> Double in
            defer { said += text.count }
            return caption.start + (whole - caption.start) * Double(said) / total
        }
        let wasCut = whole > caption.end
        let reached = starts.indices.filter { index in
            guard index > 0 else { return true }
            return starts[index] < caption.end - (wasCut ? shortestCutPart : 0)
        }
        return reached.map { index in
            VideoCaption(
                text: texts[index],
                start: starts[index],
                end: index + 1 < reached.count ? starts[index + 1] : caption.end
            )
        }
    }

    /// `text` in as few pieces as fit `maximumLines` lines each, in order, without the spaces
    /// between them.
    static func split(_ text: String, layout: VideoCaptionStrips.Layout) -> [String] {
        // A line break inside the text is a pause like any other, not a line of its own.
        let text = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let string = text as NSString
        var measure = LineMeasure(string: string, layout: layout)
        /// Where the lines of a part that starts at `start` end.
        func reach(_ start: Int) -> Int { measure.end(from: start) }
        guard string.length > 0, reach(0) < string.length else { return [text] }

        // Where a part may begin: between words, and inside one only when it fills a part by itself.
        var breaks = [0]
        for end in wordEnds(text) {
            while let last = breaks.last, reach(last) < end { breaks.append(reach(last)) }
            if let last = breaks.last, end > last { breaks.append(end) }
        }
        // Each break with those a part that starts there may end at: only the few within two lines, so
        // a text of any length is split in time proportional to it.
        let ends = breaks.indices.map { from in
            let furthest = reach(breaks[from])
            return breaks[(from + 1)...].prefix { $0 <= furthest }.indices
        }
        // The fewest parts that take the text up to each break.
        var fewest = [0] + Array(repeating: Int.max, count: breaks.count - 1)
        for from in breaks.indices where fewest[from] < Int.max {
            for to in ends[from] { fewest[to] = min(fewest[to], fewest[from] + 1) }
        }
        guard let count = fewest.last, count > 1, count < Int.max else { return [text] }

        // Among the ways to make that many parts, the most even one that breaks at pauses. Every part
        // of such a way ends at a break reached in the fewest parts, so only those steps count.
        let even = Double(string.length) / Double(count)
        var costs = [0.0] + Array(repeating: Double.infinity, count: breaks.count - 1)
        var origins = Array(repeating: 0, count: breaks.count)
        for from in breaks.indices where costs[from] < .infinity {
            for to in ends[from] where fewest[to] == fewest[from] + 1 {
                let uneven = (Double(breaks[to] - breaks[from]) - even) / even
                let cost = costs[from] + uneven * uneven + penalty(before: breaks[to], in: string)
                if cost < costs[to] {
                    costs[to] = cost
                    origins[to] = from
                }
            }
        }
        var parts: [String] = []
        var to = breaks.count - 1
        while to > 0 {
            let from = origins[to]
            let piece = string.substring(with: NSRange(location: breaks[from], length: breaks[to] - breaks[from]))
            parts.append(piece.trimmingCharacters(in: .whitespaces))
            to = from
        }
        return parts.reversed().filter { !$0.isEmpty }
    }

    /// Measures lines anywhere in a text at the same cost: a typesetter walks its text from the
    /// beginning to suggest a break, so it is given a short stretch from near the line instead.
    private struct LineMeasure {
        let string: NSString
        let layout: VideoCaptionStrips.Layout
        private var base = 0
        private var length = 0
        private var typesetter: CTTypesetter?

        private static let stretch = 1_000

        init(string: NSString, layout: VideoCaptionStrips.Layout) {
            self.string = string
            self.layout = layout
        }

        /// Where `maximumLines` lines that start at `start` end.
        mutating func end(from start: Int) -> Int {
            if typesetter == nil || start < base || start >= base + Self.stretch / 2 { load(from: start, length: Self.stretch) }
            while let typesetter {
                var end = start
                for _ in 0..<VideoCaptionStrips.maximumLines where end < base + length {
                    end += max(1, CTTypesetterSuggestLineBreak(typesetter, end - base, layout.width))
                }
                // A line that ends with the stretch may go on past it.
                guard end >= base + length, base + length < string.length else { return min(end, string.length) }
                load(from: start, length: 2 * length)
            }
            return string.length
        }

        private mutating func load(from start: Int, length wanted: Int) {
            base = start
            length = min(wanted, string.length - start)
            typesetter = layout.typesetter(string.substring(with: NSRange(location: base, length: length)))
        }
    }

    /// The end of each stretch that stays on one line, by the language's own rules (Chinese has no
    /// spaces), up to the text's end.
    private static func wordEnds(_ text: String) -> [Int] {
        let length = text.utf16.count
        guard let tokenizer = CFStringTokenizerCreate(
            nil, text as CFString, CFRange(location: 0, length: length), kCFStringTokenizerUnitLineBreak, nil
        ) else { return [length] }
        var ends: [Int] = []
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            ends.append(range.location + range.length)
        }
        if ends.last != length { ends.append(length) }
        return ends
    }

    /// What a part costs for ending at `index`: nothing at the end of a sentence (or of the text), a
    /// little at another pause, more between any two words.
    private static func penalty(before index: Int, in string: NSString) -> Double {
        guard index < string.length else { return 0 }
        var last = index - 1
        while last > 0, string.character(at: last) == 0x20 { last -= 1 }
        switch UnicodeScalar(string.character(at: last)).map(Character.init) {
        case ".", "!", "?", "…", "。", "！", "？": return 0
        case ",", ";", ":", "、", "，", "；", "：": return 0.05
        default: return 0.25
        }
    }
}
