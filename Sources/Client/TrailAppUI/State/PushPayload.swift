import Foundation

/// The editor keeps keys in document order and numbers in their original spelling.
/// Values are never inferred from the text of a string (including Firebase data).
public struct PushField: Identifiable, Equatable, Sendable {
    public enum Kind: CaseIterable, Identifiable, Sendable {
        case text, number, boolean, object, array, null

        public var id: Self { self }
        public var container: Bool { self == .object || self == .array }
    }

    public let id = UUID()
    public var key: String
    public var kind: Kind
    public var value: String
    public var children: [PushField]

    public init(key: String, kind: Kind = .text, value: String = "", children: [PushField] = []) {
        self.key = key
        self.kind = kind
        self.value = value
        self.children = children
    }

    public subscript(_ name: String) -> PushField? {
        guard kind == .object else { return nil }
        return children.first { $0.key == name }
    }

    public var text: String? { kind == .text ? value : nil }

    fileprivate var apsObjectID: UUID? {
        guard let aps = self["aps"], aps.kind == .object else { return nil }
        return aps.id
    }

    public func alert(android: Bool) -> PushField? {
        let node = android ? self["notification"] : self["aps"]?["alert"]
        guard let string = node?.text else { return node }
        return PushField(key: "alert", kind: .object, children: [PushField(key: "body", value: string)])
    }

    public static func example(android: Bool, title: String, body: String, dataOnly: Bool = false) -> Self {
        let order = Self(key: "order", value: "42")
        let alert = Self(key: android ? "notification" : "alert", kind: .object, children: [
            Self(key: "title", value: title),
            Self(key: "body", value: body),
        ])
        if android {
            let data = Self(key: "data", kind: .object, children: [order])
            return Self(key: "", kind: .object, children: dataOnly ? [data] : [alert, data])
        }
        let background = Self(key: "content-available", kind: .number, value: "1")
        let aps = Self(key: "aps", kind: .object, children: [dataOnly ? background : alert])
        return Self(key: "", kind: .object, children: [aps, order])
    }

    public mutating func change(to next: Kind) {
        guard next != kind else { return }
        if next == .boolean { value = value == "true" ? "true" : "false" }
        if next == .number, !Self.isNumber(value) { value = "0" }
        if next.container || next == .null { value = "" }
        kind = next
    }

    private static func isNumber(_ value: String) -> Bool {
        value.wholeMatch(of: /-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?/) != nil
            && Double(value)?.isFinite == true
    }

    public var problem: PushPayloadError? {
        var count = 0
        return problem(depth: 0, count: &count)
    }

    private func problem(depth: Int, count: inout Int) -> PushPayloadError? {
        count += 1
        guard depth <= Self.maxDepth, count <= Self.maxFields else { return .tooLarge }
        if kind == .object {
            var keys = Set<String>()
            for field in children {
                if field.key.isEmpty { return .missingKey }
                if !keys.insert(field.key).inserted { return .duplicate(field.key) }
            }
        }
        if kind.container {
            for child in children {
                if let problem = child.problem(depth: depth + 1, count: &count) { return problem }
            }
        } else if kind == .number, !Self.isNumber(value) {
            return .invalidNumber
        }
        return nil
    }

    func json(indent: String = "") throws -> String {
        func quoted(_ string: String) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            return String(decoding: try encoder.encode(string), as: UTF8.self)
        }
        switch kind {
        case .text: return try quoted(value)
        case .null: return "null"
        case .number, .boolean: return value
        case .array, .object:
            let (open, close) = kind == .array ? ("[", "]") : ("{", "}")
            if children.isEmpty { return open + close }
            let pad = indent + "  "
            let rows = try children.map { child in
                let label = kind == .array ? "" : try quoted(child.key) + ": "
                return pad + label + (try child.json(indent: pad))
            }
            return open + "\n" + rows.joined(separator: ",\n") + "\n" + indent + close
        }
    }

    private static let maxDepth = 32
    private static let maxFields = 512

    public static func read(_ source: String) throws -> Self {
        guard source.utf8.count <= PushDraft.inputLimit else { throw PushPayloadError.tooLarge }
        var reader = Reader(rest: Array(source.utf8)[...])
        let root = try reader.field(key: "", depth: 0)
        guard root.kind == .object, reader.rest.isEmpty else { throw PushPayloadError.invalid }
        return root
    }

    /// Dictionaries discard duplicate keys before the editor can flag them. Read each
    /// member separately and let Foundation decode JSON string escapes.
    private struct Reader {
        // JSON delimiters are ASCII bytes. A combining mark can share a Swift
        // Character with the opening quote, but it belongs to the string.
        var rest: ArraySlice<UInt8>
        var fieldCount = 0

        mutating func consume(_ token: String) -> Bool {
            guard rest.starts(with: token.utf8) else { return false }
            rest.removeFirst(token.utf8.count)
            skipSpaces()
            return true
        }

        mutating func skipSpaces() {
            rest = rest.drop(while: { $0 == 32 || $0 == 13 || $0 == 10 || $0 == 9 })
        }

        mutating func string() throws -> String {
            guard rest.first == UInt8(ascii: "\"") else { throw PushPayloadError.invalid }
            var escaped = false
            for index in rest.indices.dropFirst() {
                let byte = rest[index]
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    let value = try JSONDecoder().decode(String.self, from: Data(rest[...index]))
                    rest = rest[(index + 1)...]
                    skipSpaces()
                    return value
                }
            }
            throw PushPayloadError.invalid
        }

        mutating func field(key: String, depth: Int) throws -> PushField {
            fieldCount += 1
            // Bound both recursion and the number of native controls in a pasted document.
            guard depth <= PushField.maxDepth, fieldCount <= PushField.maxFields else { throw PushPayloadError.tooLarge }
            skipSpaces()
            let object = consume("{")
            if object || consume("[") {
                var result = PushField(key: key, kind: object ? .object : .array)
                let end = object ? "}" : "]"
                if consume(end) { return result }
                repeat {
                    let name = object ? try string() : ""
                    guard !object || consume(":") else { throw PushPayloadError.invalid }
                    result.children.append(try field(key: name, depth: depth + 1))
                } while consume(",")
                guard consume(end) else { throw PushPayloadError.invalid }
                return result
            }
            if rest.first == UInt8(ascii: "\"") { return PushField(key: key, value: try string()) }
            if consume("true") { return PushField(key: key, kind: .boolean, value: "true") }
            if consume("false") { return PushField(key: key, kind: .boolean, value: "false") }
            if consume("null") { return PushField(key: key, kind: .null) }
            let number = String(decoding: rest.prefix(while: { "-0123456789.eE+".utf8.contains($0) }), as: UTF8.self)
            guard PushField.isNumber(number), consume(number) else { throw PushPayloadError.invalid }
            return PushField(key: key, kind: .number, value: number)
        }
    }
}

public enum PushPayloadError: Error, Equatable, Sendable {
    case invalid, tooLarge, missingKey, duplicate(String), invalidNumber
}

public struct PushDraft: Sendable {
    static let inputLimit = 65_536

    public private(set) var fields: PushField
    /// A temporarily duplicated key must not transfer protection to a different row.
    public private(set) var protectedAPSID: UUID?
    public private(set) var source = ""
    public private(set) var problem: PushPayloadError?
    public private(set) var incompleteJSON = false

    public init(_ initial: PushField) {
        fields = initial
        edit(initial)
    }

    public mutating func edit(_ next: PushField) {
        fields = next
        incompleteJSON = false
        problem = next.problem
        guard problem == nil else { return }
        do {
            let json = try next.json()
            guard json.utf8.count <= Self.inputLimit else {
                problem = .tooLarge
                return
            }
            source = json
            protectedAPSID = next.apsObjectID
        } catch {
            AppUILog.files.debug("Push field encoding failed")
            problem = .invalid
        }
    }

    /// A temporarily incomplete object stays in the editor. The preview and Revert use
    /// the last complete object, and no previous message can be sent by mistake.
    public mutating func type(_ json: String) {
        source = json
        incompleteJSON = true
        do {
            let next = try PushField.read(json)
            problem = next.problem
            guard problem == nil else { return }
            fields = next
            protectedAPSID = next.apsObjectID
            incompleteJSON = false
        } catch let issue as PushPayloadError {
            problem = issue
        } catch {
            AppUILog.files.debug("Push editor has an incomplete JSON string")
            problem = .invalid
        }
    }
}
