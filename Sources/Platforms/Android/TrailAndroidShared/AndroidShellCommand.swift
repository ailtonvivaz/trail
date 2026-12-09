import Foundation

/// The one POSIX quoting for text that reaches the device shell. `adb shell <args>` joins its
/// arguments with spaces and hands the result to the device's `sh`, which parses it again: any
/// `&`, `;`, `$(...)`, quote or space inside an argument is shell syntax unless it is quoted
/// here first.
package enum AndroidShell {
    /// `value` as exactly one shell word: single quotes around it, each inner `'` written as
    /// `'\''` (close, escaped quote, reopen). The empty string is `''`.
    package static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Like `quote`, but a value made only of characters no shell reads (ASCII letters, digits and
    /// `_ . / : @ % + , - =`: a package name, a PIN, a path, base64; a word here is never the first
    /// of a command, so `=` cannot start an assignment) stays as it is, so ordinary commands
    /// read the same on the wire. Still exactly one shell word.
    package static func quoteUnlessPlain(_ value: String) -> String {
        if isPlain(value) { return value }
        return quote(value)
    }

    package static func isPlain(_ value: String) -> Bool {
        let extra: Set<Character> = ["_", ".", "/", ":", "@", "%", "+", ",", "-", "="]
        return !value.isEmpty && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || extra.contains($0)) }
    }
}

/// A command for the device shell, built word by word. A word is either a `literal` the Trail
/// source wrote (a command name, a flag, an Android constant: emitted as is) or a `value` that
/// came from outside (a URL, text, a bundle id, a path, a locale: quoted unless it holds only
/// characters no shell reads). A `String`
/// variable never becomes a literal by accident: only a string literal at the call site does.
package struct AndroidShellCommand: Sendable, Hashable {
    package enum Word: Sendable, Hashable, ExpressibleByStringLiteral {
        /// Trusted text written in Trail's source, emitted unquoted.
        case literal(String)
        /// Data from outside Trail, emitted as exactly one shell word.
        case value(String)

        package init(stringLiteral value: String) {
            self = .literal(value)
        }

        package var rendered: String {
            switch self {
            case let .literal(text): text
            case let .value(text): AndroidShell.quoteUnlessPlain(text)
            }
        }
    }

    package let words: [Word]

    package init(_ words: [Word]) {
        self.words = words
    }

    package init(_ words: Word...) {
        self.words = words
    }

    /// The command line the device shell parses.
    package var script: String {
        words.map(\.rendered).joined(separator: " ")
    }

    /// Arguments for `adb [-s serial]`: `shell` and one argument per word. adb joins them with
    /// spaces for the device shell, which is why every external word is already quoted here.
    package var adbArguments: [String] {
        ["shell"] + words.map(\.rendered)
    }
}
