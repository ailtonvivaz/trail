/// Limits and the checks that run on the text before Yams composes it.
///
/// Yams replaces an alias with the whole anchored node and walks a node recursively, so a few
/// lines of nested aliases or brackets can cost exponential time or a stack overflow inside the
/// parser itself, before any node exists. These checks read the text once, in linear time, and
/// stop such a file with a diagnostic at the line and column that crosses the limit.
public enum ScenarioLimits {
    /// The text of one file, in UTF-8 bytes.
    public static let sourceBytes = 1_048_576
    /// Nested collections (block and flow) in one file.
    public static let depth = 64
    /// One scalar, in UTF-8 bytes.
    public static let scalarBytes = 65_536
    /// `*` characters that could start an alias (after a blank, a line start or one of `[{,:`), anywhere in
    /// one file, quoted or not. Every alias needs one, and `n` aliases can multiply a node at most
    /// about 3^(n/3) times, so this bounds the work Yams does on an alias even if the text scan
    /// misses it. A `*` inside a word (`*bold*`, `a*b`) never starts one and is not counted.
    public static let asterisks = 40
    /// Nodes the reader visits across all its walks of one file: a file of the size limit holds
    /// about half a million nodes at most, and each of the four walks visits each once.
    public static let nodeVisits = 4_000_000
    public static let steps = 1_000
    public static let variables = 200
}

enum ScenarioSourceGuard {
    /// The first problem that makes the text unsafe to compose, or `nil`.
    static func firstProblem(in source: String) -> ScenarioDiagnostic? {
        let size = source.utf8.count
        if size > ScenarioLimits.sourceBytes {
            return tooLarge(
                .init(line: 1, column: 1), .fileSize, ScenarioLimits.sourceBytes,
                "The file is \(size) bytes; a Scenario file has at most \(ScenarioLimits.sourceBytes) bytes."
            )
        }
        let bytes = Array(source.utf8)
        if let found = unsupportedText(in: bytes) { return found }
        var scanner = Scanner(bytes: bytes)
        if let found = scanner.run() { return found }
        return tooManyAsterisks(in: bytes)
    }

    /// A backstop that holds whatever the scan misses: an alias needs a `*` that follows a blank, a
    /// line start or a flow indicator, so the count bounds what Yams can do with aliases. Read after
    /// the scan, so a real alias is reported at itself.
    private static func canStartAlias(after previous: UInt8?) -> Bool {
        guard let previous else { return true }
        return [" ", "\t", "\n", "\r", "[", "{", ",", ":"].contains(Character(UnicodeScalar(previous)))
    }

    private static func tooManyAsterisks(in bytes: [UInt8]) -> ScenarioDiagnostic? {
        var line = 1
        var lineStart = 0
        var asterisks = 0
        for (index, byte) in bytes.enumerated() {
            if byte == UInt8(ascii: "*"), canStartAlias(after: index > 0 ? bytes[index - 1] : nil) {
                asterisks += 1
                if asterisks > ScenarioLimits.asterisks {
                    let column = bytes[lineStart..<index].reduce(1) { $0 + ($1 & 0xC0 != 0x80 ? 1 : 0) }
                    return tooLarge(
                        .init(line: line, column: column), .aliases, ScenarioLimits.asterisks,
                        "The file has more than \(ScenarioLimits.asterisks) `*` characters that start a word; a Scenario has no aliases, so this many is refused."
                    )
                }
            } else if byte == UInt8(ascii: "\n") || (byte == UInt8(ascii: "\r") && bytes[safe: index + 1] != UInt8(ascii: "\n")) {
                line += 1
                lineStart = index + 1
            }
        }
        return nil
    }

    /// Text the scan below cannot read the way libyaml does, or that would let it be fooled, refused at its position:
    /// - libyaml also ends a line at U+0085, U+2028 and U+2029; the scan ends it only at `\n` and `\r`.
    /// - libyaml skips a U+FEFF at the start of any line and the scan would read it as text, so what
    ///   follows could pass unseen. A leading one is removed by the caller before the guard runs.
    private static func unsupportedText(in bytes: [UInt8]) -> ScenarioDiagnostic? {
        var line = 1
        var column = 1
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            let isNEL = byte == 0xC2 && bytes[safe: index + 1] == 0x85
            let isSeparator = byte == 0xE2 && bytes[safe: index + 1] == 0x80
                && (bytes[safe: index + 2] == 0xA8 || bytes[safe: index + 2] == 0xA9)
            if isNEL || isSeparator {
                return problem(
                    .init(line: line, column: column),
                    "The Unicode line separators U+0085, U+2028 and U+2029 are not supported; end a line with a line feed."
                )
            }
            if byte == 0xEF, bytes[safe: index + 1] == 0xBB, bytes[safe: index + 2] == 0xBF {
                return problem(
                    .init(line: line, column: column),
                    "The byte order mark U+FEFF is only allowed once, at the start of the file."
                )
            }
            if byte == UInt8(ascii: "\n") || (byte == UInt8(ascii: "\r") && bytes[safe: index + 1] != UInt8(ascii: "\n")) {
                line += 1
                column = 1
            } else if byte & 0xC0 != 0x80 {
                column += 1
            }
            index += 1
        }
        return nil
    }

    private static func problem(_ position: ScenarioSourcePosition, _ message: String) -> ScenarioDiagnostic {
        .init(position: position, path: "", code: .syntax, message: message)
    }

    private static func tooLarge(
        _ position: ScenarioSourcePosition, _ kind: ScenarioDiagnostic.Limit.Kind, _ maximum: Int, _ message: String
    ) -> ScenarioDiagnostic {
        .init(position: position, path: "", limit: .init(kind, maximum: maximum), message: message)
    }

    /// A lexical pass that only knows where a YAML token can start: in quoted text, block
    /// scalars, comments and inside a plain scalar, `&` and `*` are text. Doubt resolves toward
    /// reading more, never less: an unusual layout may be refused, an alias is never missed.
    private struct Scanner {
        let bytes: [UInt8]
        var index = 0
        var line = 1
        var lineStart = 0
        var flowDepth = 0
        var indents: [Int] = []
        var quote: UInt8?
        var blockParent: Int?
        /// Set when the last line ended inside a plain scalar: lines indented deeper than this (any
        /// line, inside brackets) continue the scalar and are text, not tokens.
        var plainParent: Int?

        init(bytes: [UInt8]) {
            self.bytes = bytes
        }

        static let space = UInt8(ascii: " ")
        static let tab = UInt8(ascii: "\t")
        static let newline = UInt8(ascii: "\n")
        static let carriageReturn = UInt8(ascii: "\r")

        func isBreak(_ byte: UInt8?) -> Bool { byte == nil || byte == Self.newline || byte == Self.carriageReturn }
        func isBlank(_ byte: UInt8?) -> Bool { byte == Self.space || byte == Self.tab || isBreak(byte) }

        func position(at offset: Int) -> ScenarioSourcePosition {
            // Columns count characters, like Yams: skip UTF-8 continuation bytes.
            var column = 1
            var cursor = lineStart
            while cursor < offset {
                if bytes[cursor] & 0xC0 != 0x80 { column += 1 }
                cursor += 1
            }
            return .init(line: line, column: column)
        }

        mutating func run() -> ScenarioDiagnostic? {
            while index < bytes.count {
                if let found = scanLine() { return found }
                // `index` is at the line break (or the end).
                if index < bytes.count {
                    if bytes[index] == Self.carriageReturn, index + 1 < bytes.count, bytes[index + 1] == Self.newline {
                        index += 1
                    }
                    index += 1
                    line += 1
                    lineStart = index
                }
            }
            return nil
        }

        /// Reads to the end of the current line. Leaves `index` on its break.
        mutating func scanLine() -> ScenarioDiagnostic? {
            var cursor = index
            if let open = quote {
                guard let end = closeQuote(open, from: &cursor) else { index = cursor; return nil }
                quote = nil
                return scanTokens(from: end, afterQuote: true, entry: 0, firstTokenColumn: nil, dashColumn: -1, dashes: 0, expectToken: false, continuationParent: nil)
            }
            var indent = 0
            while cursor < bytes.count, bytes[cursor] == Self.space {
                cursor += 1
                indent += 1
            }
            if let parent = plainParent {
                if isBreak(bytes[safe: cursor]) {
                    index = cursor
                    return nil
                }
                if bytes[safe: cursor] != UInt8(ascii: "#"), flowDepth > 0 || indent > parent {
                    return scanTokens(from: cursor, afterQuote: false, entry: indent, firstTokenColumn: nil, dashColumn: -1, dashes: 0, expectToken: false, continuationParent: parent)
                }
                plainParent = nil
            }
            if let parent = blockParent {
                if isBreak(bytes[safe: cursor]) || indent > parent {
                    index = skipToBreak(from: cursor)
                    return nil
                }
                blockParent = nil
            }
            if bytes[safe: cursor] == UInt8(ascii: "%"), indent == 0 {
                index = skipToBreak(from: cursor)
                return nil
            }
            if flowDepth == 0, !isBreak(bytes[safe: cursor]), bytes[safe: cursor] != UInt8(ascii: "#") {
                if indent == 0, isDocumentMarker(at: cursor) {
                    indents.removeAll()
                    cursor += 3
                } else {
                    while let last = indents.last, last >= indent { indents.removeLast() }
                    indents.append(indent)
                }
                if indents.count > ScenarioLimits.depth {
                    return depthProblem(at: cursor)
                }
            }
            return scanTokens(from: cursor, afterQuote: false, entry: indent, firstTokenColumn: nil, dashColumn: -1, dashes: 0, expectToken: true, continuationParent: nil)
        }

        func isDocumentMarker(at cursor: Int) -> Bool {
            let marker = bytes[safe: cursor]
            guard marker == UInt8(ascii: "-") || marker == UInt8(ascii: "."),
                  bytes[safe: cursor + 1] == marker, bytes[safe: cursor + 2] == marker
            else { return false }
            return isBlank(bytes[safe: cursor + 3])
        }

        func depthProblem(at cursor: Int) -> ScenarioDiagnostic {
            tooLarge(position(at: cursor), .nesting, ScenarioLimits.depth, "The file nests collections deeper than \(ScenarioLimits.depth) levels.")
        }

        func skipToBreak(from start: Int) -> Int {
            var cursor = start
            while !isBreak(bytes[safe: cursor]) { cursor += 1 }
            return cursor
        }

        /// From `cursor` (just after the opening quote, or at the start of a continuation line)
        /// to just past the closing quote on this line; `nil` when the line ends first.
        func closeQuote(_ open: UInt8, from cursor: inout Int) -> Int? {
            while cursor < bytes.count, !isBreak(bytes[cursor]) {
                let byte = bytes[cursor]
                if open == UInt8(ascii: "\""), byte == UInt8(ascii: "\\") {
                    // An escaped line break stays for `run()`, which counts the line.
                    cursor += isBreak(bytes[safe: cursor + 1]) ? 1 : 2
                    continue
                }
                if byte == open {
                    if open == UInt8(ascii: "'"), bytes[safe: cursor + 1] == open {
                        cursor += 2
                        continue
                    }
                    return cursor + 1
                }
                cursor += 1
            }
            cursor = min(cursor, bytes.count)
            return nil
        }

        mutating func scanTokens(
            from start: Int,
            afterQuote: Bool,
            entry: Int,
            firstTokenColumn initialFirst: Int?,
            dashColumn initialDash: Int,
            dashes initialDashes: Int,
            expectToken initialExpect: Bool,
            continuationParent: Int?
        ) -> ScenarioDiagnostic? {
            var cursor = start
            var expectToken = initialExpect
            var firstTokenColumn = initialFirst
            var dashColumn = initialDash
            var dashes = initialDashes
            var sawColon = false
            var inPlain = false
            plainParent = nil
            var previous: UInt8 = afterQuote ? UInt8(ascii: "\"") : Self.space

            while cursor < bytes.count, !isBreak(bytes[cursor]) {
                let byte = bytes[cursor]
                let column = cursor - lineStart
                let next = bytes[safe: cursor + 1]
                switch byte {
                case Self.space, Self.tab:
                    cursor += 1
                    previous = Self.space
                    continue
                case UInt8(ascii: "#") where isBlank(previous) || cursor == lineStart:
                    index = skipToBreak(from: cursor)
                    return nil
                case UInt8(ascii: "&"), UInt8(ascii: "*"):
                    if expectToken {
                        let name = byte == UInt8(ascii: "&") ? "anchors (&name)" : "aliases (*name)"
                        return problem(
                            position(at: cursor),
                            "YAML \(name) are not supported in a Scenario; write the value out."
                        )
                    }
                case UInt8(ascii: "\""), UInt8(ascii: "'"):
                    if expectToken {
                        var inner = cursor + 1
                        guard let end = closeQuote(byte, from: &inner) else {
                            quote = byte
                            index = inner
                            return nil
                        }
                        cursor = end
                        previous = byte
                        inPlain = false
                        expectToken = false
                        if firstTokenColumn == nil { firstTokenColumn = column }
                        // A quoted key: `"a": b` and `"a":b` (flow) both end the key here.
                        if bytes[safe: cursor] == UInt8(ascii: ":"), isBlank(bytes[safe: cursor + 1]) || flowDepth > 0 {
                            cursor += 1
                            expectToken = true
                            previous = Self.space
                            sawColon = true
                        }
                        continue
                    }
                case UInt8(ascii: "|"), UInt8(ascii: ">"):
                    if expectToken, flowDepth == 0 {
                        // A plain scalar never starts with `|` or `>`: this is a block scalar header,
                        // and its indented lines are text.
                        let owner = (firstTokenColumn == nil || firstTokenColumn == column) ? dashColumn : (firstTokenColumn ?? entry)
                        // A header alone on its line (`key:` then `|`) has no dash or key before it
                        // on this line: its owner is the enclosing collection, one level up.
                        blockParent = owner >= 0 ? owner : (indents.dropLast().last ?? -1)
                        index = skipToBreak(from: cursor + 1)
                        return nil
                    }
                case UInt8(ascii: "["), UInt8(ascii: "{"):
                    if expectToken {
                        flowDepth += 1
                        if indents.count + dashes + flowDepth > ScenarioLimits.depth { return depthProblem(at: cursor) }
                        if firstTokenColumn == nil { firstTokenColumn = column }
                        cursor += 1
                        previous = byte
                        inPlain = false
                        expectToken = true
                        continue
                    }
                case UInt8(ascii: "]"), UInt8(ascii: "}"):
                    if flowDepth > 0 {
                        flowDepth -= 1
                        cursor += 1
                        previous = byte
                        inPlain = false
                        expectToken = false
                        continue
                    }
                case UInt8(ascii: ","):
                    if flowDepth > 0 {
                        cursor += 1
                        inPlain = false
                        previous = byte
                        expectToken = true
                        continue
                    }
                case UInt8(ascii: "-"), UInt8(ascii: "?"):
                    // `? ` is an explicit key in a flow collection too; `- ` only starts a block entry.
                    if expectToken, isBlank(next), flowDepth == 0 || byte == UInt8(ascii: "?") {
                        dashColumn = column
                        dashes += 1
                        if indents.count + dashes - 1 + flowDepth > ScenarioLimits.depth { return depthProblem(at: cursor) }
                        cursor += 1
                        previous = Self.space
                        firstTokenColumn = nil
                        inPlain = false
                        expectToken = true
                        continue
                    }
                case UInt8(ascii: ":"):
                    // In a flow collection every `:` may end a key (`{"a":*x}`, `{[a]:*x}`): reading the
                    // next token as a node only ever reads more.
                    if isBlank(next) || flowDepth > 0 {
                        cursor += 1
                        previous = Self.space
                        inPlain = false
                        sawColon = true
                        expectToken = true
                        if firstTokenColumn == nil { firstTokenColumn = column }
                        continue
                    }
                case UInt8(ascii: "!"):
                    if expectToken {
                        // A tag precedes its node: skip it and keep expecting one.
                        if next == UInt8(ascii: "<") {
                            // A verbatim tag `!<...>` runs to its `>`.
                            while cursor < bytes.count, !isBreak(bytes[cursor]), bytes[cursor] != UInt8(ascii: ">") { cursor += 1 }
                            if cursor < bytes.count, bytes[cursor] == UInt8(ascii: ">") { cursor += 1 }
                        } else {
                            // In a flow collection a tag also ends at its indicators.
                            while cursor < bytes.count, !isBlank(bytes[cursor]) {
                                if flowDepth > 0, [UInt8(ascii: ","), UInt8(ascii: "["), UInt8(ascii: "]"), UInt8(ascii: "{"), UInt8(ascii: "}")].contains(bytes[cursor]) { break }
                                cursor += 1
                            }
                        }
                        previous = Self.space
                        continue
                    }
                default:
                    break
                }
                if firstTokenColumn == nil { firstTokenColumn = column }
                expectToken = false
                inPlain = true
                previous = byte
                cursor += 1
            }
            index = min(cursor, bytes.count)
            if inPlain {
                let own = (dashColumn >= 0 && !sawColon) ? dashColumn : (firstTokenColumn ?? entry)
                plainParent = flowDepth > 0 ? -1 : (continuationParent ?? own)
            }
            return nil
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
