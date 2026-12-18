import CoreGraphics
import Foundation

/// Where VoiceOver put its cursor, read from a `Will set element:` line of the `vot` log.
public struct VoiceOverLogCursor: Equatable, Sendable {
    /// Text between the `<AXUIElement: …> } ` marker and the frame; nil when empty.
    public let label: String?
    /// Screen points, from the last `{{x, y}, {w, h}}` of the line.
    public let frame: CGRect
    /// Token after the frame; nil when absent.
    public let bundleID: String?

    public init(label: String?, frame: CGRect, bundleID: String?) {
        self.label = label
        self.frame = frame
        self.bundleID = bundleID
    }
}

/// What an app posted with `UIAccessibility.post(.announcement)`, read from a `Received note: Announcement.` line of the
/// `vot` log (VOTNotifications).
public struct VoiceOverLogAnnouncement: Equatable, Sendable {
    public let text: String
    /// The posting app's process id; nil when the line has none.
    public let pid: UInt32?
    /// The posting app's process name; nil when the line has none.
    public let processName: String?

    public init(text: String, pid: UInt32?, processName: String?) {
        self.text = text
        self.pid = pid
        self.processName = processName
    }
}

/// One line of the `vot` (VoiceOverTouch) process log (physical iPhone and iOS Simulator alike), classified for the screen reader.
///
/// Pure text parsing, no I/O. A line that carries a marker but does not parse is `.unrecognized`, so a format change
/// on a new iOS shows up instead of reading as silence.
public enum VoiceOverLogLine: Equatable, Sendable {
    /// Non-empty `Action: '…'` parts of one output request, in order.
    case speech(parts: [String])
    /// Only `Will set element:`; `Proposing current element:` is a proposal, not focus.
    case cursor(VoiceOverLogCursor)
    /// `Received note: Announcement.`: what an app asked VoiceOver to say, apart from element speech.
    case announcement(VoiceOverLogAnnouncement)
    /// `Run Item => Utterance [ id: X, …]`: the speech queue began saying the newest request (its
    /// behavior is `replace`, so an older request not yet begun was dropped). nil when it has no id.
    case speechStarted(utterance: String?)
    /// `Completed utterance with id X`: the voice is done with that utterance. Said to its end, it is
    /// the only line that tells so; cut short, it comes after `speechStopped`.
    case speechCompleted(utterance: String)
    /// `Stopping audio queue, canceling N pending buffers`: the voice was stopped; pending buffers
    /// left mean it was cut short. Speech said to its end does not log it.
    case speechStopped(cut: Bool)
    /// Has the marker but did not match: the format changed.
    case unrecognized(marker: String)

    private static let speechMarker = "OutputRequest:"
    private static let requestTaskMarker = "_AXMOutputRequestTask"
    private static let actionMarker = "Action: '"
    private static let cursorMarker = "Will set element:"
    private static let noteMarker = "VoiceOver Received note:"
    private static let announcementNote = "VoiceOver Received note: Announcement."
    private static let speechStartedMarker = "Run Item => Utterance"
    private static let speechCompletedMarker = "Completed utterance with id"
    private static let speechStoppedMarker = "Stopping audio queue"

    /// nil = a line the reader does not use.
    public static func parse(_ message: String) -> VoiceOverLogLine? {
        if message.hasPrefix(cursorMarker) {
            return parseCursor(message)
        }
        if message.hasPrefix(speechStartedMarker) {
            return .speechStarted(utterance: utteranceID(in: message))
        }
        if message.hasPrefix(speechCompletedMarker) {
            let id = message.dropFirst(speechCompletedMarker.count).trimmingCharacters(in: .whitespacesAndNewlines)
            return id.isEmpty ? .unrecognized(marker: speechCompletedMarker) : .speechCompleted(utterance: id)
        }
        if message.hasPrefix(speechStoppedMarker) {
            return parseSpeechStopped(message)
        }
        if message.hasPrefix(noteMarker) {
            return message.hasPrefix(announcementNote) ? parseAnnouncement(message) : nil
        }
        if message.contains(speechMarker), !message.contains(requestTaskMarker) {
            return parseSpeech(message)
        }
        return nil
    }

    /// Each `Action: '<text>'` line is one part. The text may hold `'`, `,` and `:`, so it runs to the last `'`.
    private static func parseSpeech(_ message: String) -> VoiceOverLogLine {
        var parts: [String] = []
        var sawAction = false
        for line in message.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let start = line.range(of: actionMarker),
                  let end = line.range(of: "'", options: .backwards),
                  end.lowerBound >= start.upperBound
            else { continue }
            sawAction = true
            let text = String(line[start.upperBound..<end.lowerBound])
            if !text.trimmingCharacters(in: .whitespaces).isEmpty {
                parts.append(text)
            }
        }
        guard sawAction else { return .unrecognized(marker: "OutputRequest") }
        return .speech(parts: parts)
    }

    /// The `<id>` of `Utterance [ id: <id>, …]`.
    private static func utteranceID(in message: String) -> String? {
        guard let start = message.range(of: "[ id: "),
              let end = message.range(of: ",", range: start.upperBound..<message.endIndex),
              start.upperBound < end.lowerBound
        else { return nil }
        return String(message[start.upperBound..<end.lowerBound])
    }

    /// `Stopping audio queue, canceling <N> pending buffers`.
    private static func parseSpeechStopped(_ message: String) -> VoiceOverLogLine {
        let words = message.split(separator: " ")
        guard let index = words.firstIndex(of: "canceling"), words.index(after: index) < words.endIndex,
              let pending = Int(words[words.index(after: index)])
        else { return .unrecognized(marker: speechStoppedMarker) }
        return .speechStopped(cut: pending > 0)
    }

    /// `data = "<text>";`, `pid = N;` and `processName = "<name>";` of the note's dictionary. `<null>` or no data is
    /// unrecognized: the note carries no text to say.
    private static func parseAnnouncement(_ message: String) -> VoiceOverLogLine {
        let unrecognized = VoiceOverLogLine.unrecognized(marker: "Announcement")
        guard let text = quotedValue(of: "data", in: message), text != "<null>" else { return unrecognized }
        var pid: UInt32?
        for line in message.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("pid = "), trimmed.hasSuffix(";") {
                pid = UInt32(trimmed.dropFirst("pid = ".count).dropLast())
                break
            }
        }
        return .announcement(VoiceOverLogAnnouncement(
            text: text, pid: pid, processName: quotedValue(of: "processName", in: message)
        ))
    }

    /// The unescaped value of `<key> = "<value>";` (`\"` and `\\` unescaped; the text may span lines); nil when absent
    /// or unterminated. The key must start a line, so a text that holds `data = "` is never read as the key.
    private static func quotedValue(of key: String, in message: String) -> String? {
        let prefix = "\(key) = \""
        var searchStart = message.startIndex
        while let found = message.range(of: prefix, range: searchStart..<message.endIndex) {
            searchStart = found.upperBound
            let lineStart = message[..<found.lowerBound].lastIndex(of: "\n").map { message.index(after: $0) }
                ?? message.startIndex
            guard message[lineStart..<found.lowerBound].allSatisfy({ $0 == " " || $0 == "\t" }) else { continue }
            var value = ""
            var escaped = false
            for character in message[found.upperBound...] {
                if escaped {
                    value.append(character)
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    return value
                } else {
                    value.append(character)
                }
            }
            return nil
        }
        return nil
    }

    private static func parseCursor(_ message: String) -> VoiceOverLogLine {
        guard let (frame, frameRange) = lastFrame(in: message) else {
            return .unrecognized(marker: "Will set element")
        }
        var labelStart = message.index(message.startIndex, offsetBy: cursorMarker.count)
        if let element = message.range(of: "<AXUIElement:"),
           let close = message.range(of: "} ", range: element.upperBound..<message.endIndex) {
            labelStart = close.upperBound
        }
        var label: String?
        if labelStart <= frameRange.lowerBound {
            let text = message[labelStart..<frameRange.lowerBound].trimmingCharacters(in: .whitespaces)
            label = text.isEmpty ? nil : text
        }
        let tail = message[frameRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return .cursor(VoiceOverLogCursor(label: label, frame: frame, bundleID: tail.isEmpty ? nil : tail))
    }

    /// The last `{{x, y}, {w, h}}` of the line; a label may hold braces, so scan from the end.
    private static func lastFrame(in message: String) -> (CGRect, Range<String.Index>)? {
        var searchEnd = message.endIndex
        while let open = message.range(of: "{{", options: .backwards, range: message.startIndex..<searchEnd) {
            if let close = message.range(of: "}}", range: open.upperBound..<message.endIndex) {
                let inner = message[open.upperBound..<close.lowerBound]
                let halves = inner.components(separatedBy: "}, {")
                if halves.count == 2, let origin = pair(halves[0]), let size = pair(halves[1]) {
                    let rect = CGRect(x: origin.0, y: origin.1, width: size.0, height: size.1)
                    return (rect, open.lowerBound..<close.upperBound)
                }
            }
            searchEnd = open.lowerBound
        }
        return nil
    }

    private static func pair(_ text: String) -> (Double, Double)? {
        let numbers = text.split(separator: ",", omittingEmptySubsequences: false)
        guard numbers.count == 2,
              let first = Double(numbers[0].trimmingCharacters(in: .whitespaces)),
              let second = Double(numbers[1].trimmingCharacters(in: .whitespaces))
        else { return nil }
        return (first, second)
    }
}
