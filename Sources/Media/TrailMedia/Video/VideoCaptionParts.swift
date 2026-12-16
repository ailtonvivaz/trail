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
        let typesetter = layout.typesetter(text)
        /// Where the lines of a part that starts at `start` end.
        func reach(_ start: Int) -> Int {
            var end = start
            for _ in 0..<VideoCaptionStrips.maximumLines where end < string.length {
                end += max(1, CTTypesetterSuggestLineBreak(typesetter, end, layout.width))
            }
            return min(end, string.length)
        }
        guard string.length > 0, reach(0) < string.length else { return [text] }

        // Where a part may begin: between words, and inside one only when it fills a part by itself.
        var breaks = [0]
        for end in wordEnds(text) {
            while let last = breaks.last, reach(last) < end { breaks.append(reach(last)) }
            if let last = breaks.last, end > last { breaks.append(end) }
        }
        let reaches = breaks.map(reach)
        // The fewest parts that take the text up to each break.
        var fewest = [0] + Array(repeating: Int.max, count: breaks.count - 1)
        for from in breaks.indices.dropLast() where fewest[from] < Int.max {
            for to in (from + 1)..<breaks.count where breaks[to] <= reaches[from] {
                fewest[to] = min(fewest[to], fewest[from] + 1)
            }
        }
        guard let count = fewest.last, count > 1, count < Int.max else { return [text] }

        // Among the ways to make that many parts, the most even one that breaks at pauses.
        let even = Double(string.length) / Double(count)
        let penalties = breaks.map { penalty(before: $0, in: string) }
        var costs = [0.0] + Array(repeating: Double.infinity, count: breaks.count - 1)
        var origins: [[Int]] = []
        for _ in 0..<count {
            var next = Array(repeating: Double.infinity, count: breaks.count)
            var origin = Array(repeating: 0, count: breaks.count)
            for from in breaks.indices.dropLast() where costs[from] < .infinity {
                for to in (from + 1)..<breaks.count where breaks[to] <= reaches[from] {
                    let uneven = (Double(breaks[to] - breaks[from]) - even) / even
                    let cost = costs[from] + uneven * uneven + penalties[to]
                    if cost < next[to] {
                        next[to] = cost
                        origin[to] = from
                    }
                }
            }
            costs = next
            origins.append(origin)
        }
        var parts: [String] = []
        var to = breaks.count - 1
        for origin in origins.reversed() {
            let from = origin[to]
            let piece = string.substring(with: NSRange(location: breaks[from], length: breaks[to] - breaks[from]))
            parts.append(piece.trimmingCharacters(in: .whitespaces))
            to = from
        }
        return parts.reversed().filter { !$0.isEmpty }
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
        switch string.substring(to: index).last(where: { !$0.isWhitespace }) {
        case ".", "!", "?", "…", "。", "！", "？": return 0
        case ",", ";", ":", "、", "，", "；", "：": return 0.05
        default: return 0.25
        }
    }
}
