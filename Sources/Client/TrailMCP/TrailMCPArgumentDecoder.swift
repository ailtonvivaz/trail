import Foundation
import MCP

struct TrailMCPArgumentError: Error, Equatable, Sendable {
    let message: String
}

enum TrailMCPArgumentDecoder {
    static func decode<Arguments: Decodable>(
        _ type: Arguments.Type,
        from arguments: [String: Value],
        allowedKeys: Set<String>,
        validate: ([String: Value]) throws -> Void = { _ in }
    ) throws -> Arguments {
        try rejectUnknownKeys(in: arguments, allowedKeys: allowedKeys)
        try validate(arguments)

        do {
            let data = try JSONEncoder().encode(arguments)
            return try JSONDecoder().decode(type, from: data)
        } catch let error as TrailMCPArgumentError {
            throw error
        } catch {
            throw TrailMCPArgumentError(message: "Tool arguments are invalid.")
        }
    }

    static func object(
        _ value: Value?,
        field: String,
        allowedKeys: Set<String>
    ) throws -> [String: Value] {
        guard let value else {
            throw TrailMCPArgumentError(message: "Missing required argument: \(field).")
        }
        guard case .object(let object) = value else {
            throw TrailMCPArgumentError(message: "Argument \(field) must be an object.")
        }
        try rejectUnknownKeys(in: object, allowedKeys: allowedKeys, path: field)
        return object
    }

    static func rejectUnknownKeys(
        in object: [String: Value],
        allowedKeys: Set<String>,
        path: String? = nil
    ) throws {
        guard let unknown = object.keys.filter({ !allowedKeys.contains($0) }).sorted().first else {
            return
        }
        let qualified = path.map { "\($0).\(unknown)" } ?? unknown
        throw TrailMCPArgumentError(message: "Unknown argument: \(qualified).")
    }
}

enum TrailMCPSchema {
    static let dialect = "https://json-schema.org/draft/2020-12/schema"

    static func rootObject(
        properties: [String: Value] = [:],
        required: [String] = []
    ) -> Value {
        var fields = objectFields(properties: properties, required: required)
        fields["$schema"] = .string(dialect)
        return .object(fields)
    }

    /// `schema` (an object schema) as the root of an output schema.
    static func asRoot(_ schema: Value) -> Value {
        guard case .object(var fields) = schema else { return schema }
        fields["$schema"] = .string(dialect)
        return .object(fields)
    }

    static func object(
        properties: [String: Value] = [:],
        required: [String] = []
    ) -> Value {
        .object(objectFields(properties: properties, required: required))
    }

    static func rootOneOf(_ schemas: [Value]) -> Value {
        .object([
            "$schema": .string(dialect),
            "type": .string("object"),
            "oneOf": .array(schemas),
        ])
    }

    static func rootAnyOf(_ schemas: [Value]) -> Value {
        .object([
            "$schema": .string(dialect),
            "type": .string("object"),
            "anyOf": .array(schemas),
        ])
    }

    static func oneOf(_ schemas: [Value]) -> Value {
        .object(["oneOf": .array(schemas)])
    }

    static func array(items: Value, maximumItems: Int? = nil, description: String? = nil) -> Value {
        var fields: [String: Value] = ["type": "array", "items": items]
        if let maximumItems {
            fields["maxItems"] = .int(maximumItems)
        }
        if let description {
            fields["description"] = .string(description)
        }
        return .object(fields)
    }

    static func string(
        description: String? = nil,
        enum values: [String]? = nil,
        maximumLength: Int? = nil
    ) -> Value {
        var fields: [String: Value] = ["type": "string"]
        if let description {
            fields["description"] = .string(description)
        }
        if let values {
            fields["enum"] = .array(values.map(Value.string))
        }
        if let maximumLength {
            fields["maxLength"] = .int(maximumLength)
        }
        return .object(fields)
    }

    static func constantString(_ value: String) -> Value {
        .object([
            "type": "string",
            "const": .string(value),
        ])
    }

    static func number(
        minimum: Double? = nil,
        maximum: Double? = nil
    ) -> Value {
        var fields: [String: Value] = ["type": "number"]
        if let minimum {
            fields["minimum"] = .double(minimum)
        }
        if let maximum {
            fields["maximum"] = .double(maximum)
        }
        return .object(fields)
    }

    static func integer(minimum: Int? = nil, maximum: Int? = nil) -> Value {
        var fields: [String: Value] = ["type": "integer"]
        if let minimum {
            fields["minimum"] = .int(minimum)
        }
        if let maximum {
            fields["maximum"] = .int(maximum)
        }
        return .object(fields)
    }

    static func boolean(description: String? = nil) -> Value {
        var fields: [String: Value] = ["type": "boolean"]
        if let description { fields["description"] = .string(description) }
        return .object(fields)
    }

    private static func objectFields(
        properties: [String: Value],
        required: [String]
    ) -> [String: Value] {
        var fields: [String: Value] = [
            "type": "object",
            "properties": .object(properties),
            "additionalProperties": false,
        ]
        if !required.isEmpty {
            fields["required"] = .array(required.map(Value.string))
        }
        return fields
    }
}
