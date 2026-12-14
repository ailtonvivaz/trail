import Foundation
import TrailRuntime
import TrailToolCalls

/// The JSON Schema (2020-12) of a Scenario file, built from the tools a batch can call. Editors
/// read it through `# yaml-language-server: $schema=…`; it describes shape only — the parser and
/// the batch decoder stay the authority (variables, each argument's value, positions).
public enum ScenarioSchema {
    public static let identifier = "urn:trail:schema:scenario"

    public static func document() -> SchemaValue {
        .object([
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "$id": .string(identifier),
            "title": "Trail Scenario",
            "description": "A .trail file: steps run in order on one device, each a tool call as a batch sends it.",
            "type": "object",
            "additionalProperties": false,
            "required": ["name", "app", "steps"],
            "properties": .object([
                "name": .object(["type": "string", "minLength": 1]),
                "description": .object(["type": "string"]),
                "app": .object(["type": "string", "minLength": 1, "description": "Bundle id or package a step acts on when it names none."]),
                "platform": enumeration(DevicePlatform.allCases.map(\.rawValue)),
                "vars": .object([
                    "type": "object",
                    "propertyNames": .object(["pattern": "^[A-Z][A-Z0-9_]*$"]),
                    "additionalProperties": .object([
                        "oneOf": .array([
                            .object(["type": "string"]),
                            .object([
                                "type": "object",
                                "additionalProperties": false,
                                "properties": .object([
                                    "default": .object(["type": "string"]),
                                    "secret": .object(["type": "boolean"]),
                                ]),
                            ]),
                        ]),
                    ]),
                ]),
                "steps": .object([
                    "type": "array",
                    "minItems": 1,
                    "items": .object(["oneOf": .array(ToolCallTools.names.map(step) + [bareStep])]),
                ]),
            ]),
            "$defs": .object([
                "query": .object([
                    "oneOf": .array([
                        .object(["type": "string", "minLength": 1, "description": "The element's text or label."]),
                        .object([
                            "type": "object",
                            "additionalProperties": false,
                            "minProperties": 1,
                            "properties": .object([
                                "value": text,
                                "label": text,
                                "accessibilityIdentifier": text,
                                "role": enumeration(PerceptionRole.allCases.map(\.rawValue)),
                                "index": .object(["type": "integer", "minimum": 0]),
                            ]),
                        ]),
                    ]),
                ]),
                "duration": .object([
                    "oneOf": .array([
                        .object(["type": "string", "pattern": "^[0-9]+(\\.[0-9]+)?(ms|s)$"]),
                        .object(["type": "integer", "minimum": 1, "maximum": 60000]),
                    ]),
                ]),
            ]),
        ])
    }

    public static func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(document())
    }

    static let text: SchemaValue = .object(["type": "string", "minLength": 1])

    static func enumeration(_ values: [String]) -> SchemaValue {
        .object(["type": "string", "enum": .array(values.map(SchemaValue.string))])
    }

    /// An argument's shape where the schema can say it; the rest is the tool's own and the decoder
    /// checks it.
    static func argument(_ key: String) -> SchemaValue {
        switch key {
        case "query", "within": .object(["$ref": "#/$defs/query"])
        case "applicationId", "url", "text", "key", "button": .object(["type": "string"])
        case "relaunch", "bestEffort": .object(["type": "boolean"])
        case "maxSwipes", "fingers", "durationMilliseconds", "holdMilliseconds", "timeoutMilliseconds", "pollIntervalMilliseconds":
            .object(["type": "integer", "minimum": 0])
        default: .object([:])
        }
    }

    /// `- go_home`: a tool whose arguments are all optional may be written as its name alone.
    static var bareStep: SchemaValue {
        let tools = ToolCallTools.names.filter { tool in
            let step = ScenarioStep(tool: tool, id: nil, title: nil, summary: tool, position: nil, call: [tool: .object([:])])
            do {
                _ = try ToolCallDecoder.decode(step.callWithDefaults(app: "com.example.app"), index: 0, values: [:])
                return true
            } catch {
                // The tool needs an argument, so its name alone is not a step.
                return false
            }
        }
        return .object(["type": "string", "enum": .array(tools.map(SchemaValue.string))])
    }

    static func step(_ tool: String) -> SchemaValue {
        let keys = ToolCallDecoder.argumentKeys(of: tool) ?? []
        let arguments: SchemaValue = .object([
            "type": .array(["object", "null"]),
            "additionalProperties": false,
            "properties": .object(Dictionary(uniqueKeysWithValues: keys.sorted().map { ($0, argument($0)) })),
        ])
        return .object([
            "type": "object",
            "additionalProperties": false,
            "required": .array([.string(tool)]),
            "properties": .object([
                tool: arguments,
                "id": text,
                "title": text,
                "timeout": .object(["$ref": "#/$defs/duration"]),
            ]),
        ])
    }
}

/// A JSON value, for documents built in code (the schema).
public enum SchemaValue: Sendable, Hashable, Codable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral
{
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([SchemaValue])
    case object([String: SchemaValue])
    case null

    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: SchemaValue...) { self = .array(elements) }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .number(value):
            if value == value.rounded(), abs(value) < 1e15 { try container.encode(Int64(value)) } else { try container.encode(value) }
        case let .bool(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([SchemaValue].self) {
            self = .array(value)
        } else {
            self = try .object(container.decode([String: SchemaValue].self))
        }
    }
}
