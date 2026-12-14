import Foundation

/// A JSON value as a tool call carries it: what an MCP client sends, what a batch file holds and what a
/// scenario's YAML reads as. Numbers keep whether they were written as integers, so `5` and `5.0` decode
/// the same way the MCP tools decode them.
public enum ToolCallValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case integer(Int)
    case number(Double)
    case string(String)
    case array([ToolCallValue])
    case object([String: ToolCallValue])

    /// A short name of the JSON type, for error messages.
    var typeName: String {
        switch self {
        case .null: "null"
        case .bool: "a boolean"
        case .integer, .number: "a number"
        case .string: "text"
        case .array: "a list"
        case .object: "an object"
        }
    }
}

extension ToolCallValue: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([ToolCallValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: ToolCallValue].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .integer(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }
}

extension ToolCallValue {
    /// Every string inside, in order (object keys sorted): what `${NAME}` can appear in.
    var strings: [String] {
        switch self {
        case let .string(value): [value]
        case let .array(values): values.flatMap(\.strings)
        case let .object(values): values.keys.sorted().flatMap { values[$0]!.strings }
        default: []
        }
    }

    /// The same value with `transform` applied to every string inside.
    func mapStrings(_ transform: (String) throws -> String) rethrows -> ToolCallValue {
        switch self {
        case let .string(value): .string(try transform(value))
        case let .array(values): .array(try values.map { try $0.mapStrings(transform) })
        case let .object(values): .object(try values.mapValues { try $0.mapStrings(transform) })
        default: self
        }
    }
}
