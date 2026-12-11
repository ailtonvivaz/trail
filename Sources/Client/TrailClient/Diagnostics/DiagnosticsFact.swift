import Foundation
import TrailLogging

/// One fact of a release diagnostics archive, as a tree.
///
/// A release archive carries only Trail, and the guarantee is the type, not a filter:
/// a leaf is a number, a flag or a `TrailLogValue`, whose only constructors are the log's privacy
/// gate (a closed enum, a literal, a checked id or version, a hash). Keys are written in the
/// source. There is no way to put a `String` into the tree as it is.
indirect enum DiagnosticsFact: Sendable {
    case number(Int64)
    case flag(Bool)
    /// The only way text enters: through the log's type gate.
    case text(TrailLogValue)
    case list([DiagnosticsFact])
    case object([(key: StaticString, value: DiagnosticsFact)])
    /// Left out: a key whose value is absent is not written.
    case absent

    /// `text` when it is one of `allowed`, written as that literal; `other` otherwise.
    static func oneOf(_ text: String, _ allowed: [StaticString]) -> DiagnosticsFact {
        if let match = allowed.first(where: { $0.description == text }) {
            return .text(.public(match))
        }
        return .text(.public("other"))
    }

    static func oneOf(_ text: String?, _ allowed: [StaticString]) -> DiagnosticsFact {
        text.map { oneOf($0, allowed) } ?? .absent
    }

    /// A closed enum, by its raw value.
    static func value<Value: RawRepresentable & CaseIterable>(_ value: Value?) -> DiagnosticsFact
    where Value.RawValue == String {
        value.map { .text(.public($0)) } ?? .absent
    }

    /// An id held in a `String`: kept when it has one of Trail's id shapes, hashed otherwise.
    static func id(_ text: String?) -> DiagnosticsFact {
        text.map { .text(.id($0)) } ?? .absent
    }

    /// A version or build number: kept when it has a version's shape, `<not-a-version>` otherwise.
    static func version(_ text: String?) -> DiagnosticsFact {
        text.map { .text(.version($0)) } ?? .absent
    }

    static func integer<Value: BinaryInteger>(_ value: Value?) -> DiagnosticsFact {
        value.map { .number(Int64(clamping: $0)) } ?? .absent
    }

    static func flag(ifPresent value: Bool?) -> DiagnosticsFact {
        value.map { .flag($0) } ?? .absent
    }

    /// Pretty, with sorted keys: one archive reads like the next.
    func json() throws -> Data {
        try JSONSerialization.data(
            withJSONObject: foundationValue ?? NSNull(),
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        ) + Data("\n".utf8)
    }

    private var foundationValue: Any? {
        switch self {
        case let .number(value): return NSNumber(value: value)
        case let .flag(value): return NSNumber(value: value)
        case let .text(value): return value.description
        case let .list(items): return items.map { $0.foundationValue ?? NSNull() }
        case let .object(entries):
            var dictionary: [String: Any] = [:]
            for entry in entries {
                if let value = entry.value.foundationValue {
                    dictionary[entry.key.description] = value
                }
            }
            return dictionary
        case .absent: return nil
        }
    }
}

/// A JSON document read from a tool or a file, for picking typed values out of it. Nothing of it
/// reaches a release archive except through `DiagnosticsFact`'s constructors.
enum DiagnosticsJSON: Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([DiagnosticsJSON])
    case object([String: DiagnosticsJSON])

    init(parsing data: Data) throws {
        self.init(foundation: try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
    }

    init(foundation value: Any) {
        switch value {
        case let dictionary as [String: Any]:
            self = .object(dictionary.mapValues { DiagnosticsJSON(foundation: $0) })
        case let array as [Any]:
            self = .array(array.map { DiagnosticsJSON(foundation: $0) })
        case let string as String:
            self = .string(string)
        case let number as NSNumber:
            self = Self.isBoolean(number) ? .bool(number.boolValue) : .number(number.doubleValue)
        default:
            self = .null
        }
    }

    private static func isBoolean(_ number: NSNumber) -> Bool {
        #if canImport(Darwin)
        return CFGetTypeID(number) == CFBooleanGetTypeID()
        #else
        // swift-corelibs-foundation answers JSON true/false as its boolean subclass; a 0 or a 1 is a plain
        // NSNumber, which `as Bool` would also take (and turn `"schemaVersion": 1` into `true`).
        return String(describing: type(of: number)) == "__NSCFBoolean"
        #endif
    }

    subscript(key: String) -> DiagnosticsJSON? {
        if case let .object(dictionary) = self { return dictionary[key] }
        return nil
    }

    var string: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    var bool: Bool? {
        if case let .bool(value) = self { return value }
        return nil
    }

    /// A whole number, when it is one and fits.
    var integer: Int64? {
        guard case let .number(value) = self, value.rounded(.towardZero) == value,
              value >= -9.2e18, value <= 9.2e18
        else { return nil }
        return Int64(value)
    }

    var array: [DiagnosticsJSON]? {
        if case let .array(value) = self { return value }
        return nil
    }

    var object: [String: DiagnosticsJSON]? {
        if case let .object(value) = self { return value }
        return nil
    }
}
