import Foundation

/// Recognizes the lines a dying iOS process writes about itself in its own log: a Swift
/// trap, an uncaught Objective-C exception, a React Native fatal. Recognition only; the message is
/// the process's text, cut at the stack it appends, never reworded.
public struct CrashLogSignalReader: Sendable {
    /// Swift runtime traps print `<file>:<line>: Fatal error: …` (and the precondition variants).
    static let swiftMarkers = ["Fatal error: ", "Precondition failed: ", "Assertion failed: "]
    static let objcPrefix = "*** Terminating app due to uncaught exception"
    static let objcStackMarker = "*** First throw call stack"
    static let javascriptMarkers = ["RCTFatal", "Unhandled JS Exception: ", "Unhandled JS Exception"]

    public init() {}

    /// The crash signal `entry` carries, or nil when it is an ordinary line. `at` is when Trail
    /// read it (the clock the death is measured with).
    public func signal(in entry: LogEntry, at date: Date) -> CrashLogSignal? {
        let text = entry.message
        let pid = entry.processID.flatMap { Int32(exactly: $0) }
        let source = CrashSource(
            kind: .processLog,
            reference: entry.processID.map { "pid \($0)" },
            excerpt: entry.raw,
            capturedAt: date
        )

        if text.contains(Self.objcPrefix) {
            let message = Self.cut(text, at: Self.objcStackMarker)
            return CrashLogSignal(
                pid: pid,
                processName: entry.process,
                at: date,
                kind: .objcException,
                message: message,
                exception: CrashException(type: Self.quoted(after: "uncaught exception '", in: text)),
                // React Native's fatal rethrown as an exception carries the JS stack in its reason.
                javascriptFrames: Self.javascriptFrames(in: message),
                source: source
            )
        }
        if Self.javascriptMarkers.contains(where: { text.contains($0) }) {
            return CrashLogSignal(
                pid: pid,
                processName: entry.process,
                at: date,
                kind: .jsFatal,
                message: text,
                javascriptFrames: Self.javascriptFrames(in: text),
                source: source
            )
        }
        if Self.swiftMarkers.contains(where: { text.contains($0) }) {
            return CrashLogSignal(
                pid: pid,
                processName: entry.process,
                at: date,
                kind: .swiftFatal,
                message: text,
                source: source
            )
        }
        return nil
    }

    /// The JavaScript stack React Native appends to a fatal's text (`…, stack:` then one frame a
    /// line), as written: Hermes/JSC `name@url:line:column` (Release: `name@line:column`) and V8
    /// `at name (url:line:column)`. Stops at the first line that is not a frame (the native stack,
    /// Java frames, the end of an exception reason).
    public static func javascriptFrames(in text: String) -> [JavaScriptStackFrame]? {
        guard let marker = text.range(of: "stack:") else { return nil }
        var frames: [JavaScriptStackFrame] = []
        for raw in text[marker.upperBound...].split(separator: "\n", omittingEmptySubsequences: false) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            // The exception reason that quoted the stack closes with `'`.
            if line.hasSuffix("'") { line.removeLast() }
            if line.isEmpty { if frames.isEmpty { continue } else { break } }
            guard let frame = javascriptFrame(line) else { break }
            frames.append(frame)
            if frames.count >= maximumJavaScriptFrames { break }
        }
        return frames.isEmpty ? nil : frames
    }

    static let maximumJavaScriptFrames = 256

    /// One stack line, or nil when it is not a JavaScript frame.
    static func javascriptFrame(_ line: String) -> JavaScriptStackFrame? {
        var name: String?
        var location: Substring
        if line.hasPrefix("at ") {
            let body = line.dropFirst(3)
            if body.hasSuffix(")"), let open = body.range(of: " (", options: .backwards) {
                name = String(body[..<open.lowerBound])
                location = body[open.upperBound..<body.index(before: body.endIndex)]
            } else {
                location = body
            }
        } else if let at = line.firstIndex(of: "@") {
            name = String(line[..<at])
            location = line[line.index(after: at)...]
        } else {
            return nil
        }
        if location == "[native code]" || location == "native" {
            return JavaScriptStackFrame(functionName: name, url: nil, line: nil, column: nil)
        }
        // From the right: column, then line, then the url (absent in a Release bundle).
        var parts = location.split(separator: ":", omittingEmptySubsequences: false)
        guard let last = parts.last, let lastNumber = Int(last) else { return nil }
        parts.removeLast()
        var lineNumber = lastNumber
        var column: Int?
        if let previous = parts.last, let number = Int(previous) {
            parts.removeLast()
            lineNumber = number
            column = lastNumber
        }
        let url = parts.joined(separator: ":")
        guard !url.contains(" "), !url.contains("(") else { return nil }
        return JavaScriptStackFrame(
            functionName: name.flatMap { $0.isEmpty ? nil : $0 },
            url: url.isEmpty ? nil : url,
            line: lineNumber,
            column: column
        )
    }

    /// The text before `marker`, trimmed of the whitespace that separated them.
    static func cut(_ text: String, at marker: String) -> String {
        guard let range = text.range(of: marker) else { return text }
        return String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What follows `prefix` up to the next `'`.
    static func quoted(after prefix: String, in text: String) -> String? {
        guard let start = text.range(of: prefix)?.upperBound,
              let end = text[start...].firstIndex(of: "'")
        else { return nil }
        return String(text[start..<end])
    }
}
