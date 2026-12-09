import Foundation
import TrailRuntime

/// The JSON Schema (2020-12) of a Scenario file, built from `ScenarioVerb` and the runtime's
/// enums. Editors read it through `# yaml-language-server: $schema=…`; it describes shape only —
/// the parser stays the authority (variables, runtime limits, positions).
public enum ScenarioSchema {
    public static let identifier = "urn:trail:schema:scenario"

    public static func document() -> SchemaValue {
        .object([
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "$id": .string(identifier),
            "title": "Trail Scenario",
            "description": "A .trailscn file: a script run step by step against one device.",
            "type": "object",
            "additionalProperties": false,
            "required": ["name", "app", "steps"],
            "properties": .object([
                "name": .object(["type": "string", "minLength": 1]),
                "description": .object(["type": "string"]),
                "app": .object(["type": "string", "minLength": 1, "description": "Bundle id or package every element step acts on."]),
                "platform": enumeration(DevicePlatform.allCases.map(\.rawValue)),
                "env": .object([
                    "type": "object",
                    "propertyNames": .object(["pattern": "^[A-Z_][A-Z0-9_]*$"]),
                    "additionalProperties": .object([
                        "type": .array(["object", "null"]),
                        "additionalProperties": false,
                        "properties": .object([
                            "default": .object(["type": "string"]),
                            "required": .object(["type": "boolean"]),
                            "secret": .object(["type": "boolean"]),
                        ]),
                    ]),
                ]),
                "steps": .object([
                    "type": "array",
                    "minItems": 1,
                    "items": .object(["oneOf": .array(ScenarioVerb.allCases.map(step))]),
                ]),
            ]),
            "$defs": .object([
                "selector": selector(extra: [:]),
                "duration": .object(["type": "string", "pattern": "^[0-9]+(ms|s)$"]),
                "point": .object([
                    "oneOf": .array([
                        .object(["type": "array", "items": unit, "minItems": 2, "maxItems": 2]),
                        .object([
                            "type": "object",
                            "additionalProperties": false,
                            "required": ["x", "y"],
                            "properties": .object(["x": unit, "y": unit]),
                        ]),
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

    static let unit: SchemaValue = .object(["type": "number", "minimum": 0, "maximum": 1])
    static let selectorText: SchemaValue = .object(["type": "string", "minLength": 1])

    static func enumeration(_ values: [String]) -> SchemaValue {
        .object(["type": "string", "enum": .array(values.map(SchemaValue.string))])
    }

    static func selectorProperties() -> [String: SchemaValue] {
        [
            "value": selectorText,
            "label": selectorText,
            "id": selectorText,
            "accessibilityIdentifier": selectorText,
            "role": enumeration(PerceptionRole.allCases.map(\.rawValue)),
            "index": .object(["type": "integer", "minimum": 0]),
        ]
    }

    static func selector(extra: [String: SchemaValue]) -> SchemaValue {
        .object([
            "type": "object",
            "additionalProperties": false,
            "properties": .object(selectorProperties().merging(extra) { first, _ in first }),
        ])
    }

    static func fieldSchema(_ verb: ScenarioVerb, _ key: String) -> SchemaValue {
        switch key {
        case "app", "url": .object(["type": "string", "minLength": 1])
        case "text": .object(["type": "string"])
        case "clearState", "relaunch": .object(["type": "boolean"])
        case "duration": .object(["$ref": "#/$defs/duration"])
        case "from", "to": .object(["$ref": "#/$defs/point"])
        case "key": enumeration(InputKey.allCases.map(\.rawValue))
        case "until": enumeration(ElementWaitUntil.allCases.map(\.rawValue).filter { verb != .scroll || $0 != "disappears" })
        case "direction": enumeration(ScrollDirection.allCases.map(\.rawValue))
        case "within": .object(["oneOf": .array([selectorText, .object(["$ref": "#/$defs/selector"])])])
        case "maxSwipes": .object(["type": "integer", "minimum": 1, "maximum": .number(Double(ScrollRequest.maximumSwipes))])
        default: .object([:])
        }
    }

    static func arguments(_ verb: ScenarioVerb) -> SchemaValue {
        var properties: [String: SchemaValue] = verb.usesSelector ? selectorProperties() : [:]
        for key in verb.fieldKeys { properties[key] = fieldSchema(verb, key) }
        var mapping: [String: SchemaValue] = [
            "type": "object",
            "additionalProperties": false,
            "properties": .object(properties),
        ]
        if !verb.requiredFieldKeys.isEmpty {
            mapping["required"] = .array(verb.requiredFieldKeys.map(SchemaValue.string))
        }
        var forms: [SchemaValue] = [.object(mapping)]
        switch verb.shortForm {
        case .key: forms.append(enumeration(InputKey.allCases.map(\.rawValue)))
        case .direction: forms.append(enumeration(ScrollDirection.allCases.map(\.rawValue)))
        case .some: forms.append(.object(["type": "string", "minLength": 1]))
        case nil: break
        }
        if verb.takesNoArguments { forms.append(.object(["type": "null"])) }
        return forms.count == 1 ? forms[0] : .object(["oneOf": .array(forms)])
    }

    static func step(_ verb: ScenarioVerb) -> SchemaValue {
        let mapping: SchemaValue = .object([
            "type": "object",
            "additionalProperties": false,
            "required": .array([.string(verb.rawValue)]),
            "properties": .object([
                verb.rawValue: arguments(verb),
                "id": .object(["type": "string", "minLength": 1]),
                "title": .object(["type": "string", "minLength": 1]),
                "timeout": .object(["$ref": "#/$defs/duration"]),
            ]),
        ])
        guard verb.takesNoArguments else { return mapping }
        return .object(["oneOf": .array([mapping, .object(["const": .string(verb.rawValue)])])])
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
