import MCP

/// Checks a tool's structured content against its output schema, for the subset of JSON
/// Schema the Trail tools emit. A closed object schema rejects any field the model gains
/// later, and MCP clients then reject the whole response.
enum TrailMCPSchemaConformance {
    static func violations(of value: Value, against schema: Value, path: String = "$") -> [String] {
        guard let schema = schema.objectValue else { return ["\(path): schema is not an object"] }
        var found: [String] = []

        if let branches = schema["anyOf"]?.arrayValue {
            if !branches.contains(where: { violations(of: value, against: $0, path: path).isEmpty }) {
                found.append("\(path): matches no anyOf branch")
            }
        }
        if let branches = schema["oneOf"]?.arrayValue {
            let matches = branches.filter { violations(of: value, against: $0, path: path).isEmpty }
            if matches.count != 1 {
                found.append("\(path): matches \(matches.count) oneOf branches")
            }
        }
        if let type = schema["type"]?.stringValue, !matches(value, type: type) {
            return found + ["\(path): expected \(type), got \(value)"]
        }
        if let constant = schema["const"], constant != value {
            found.append("\(path): expected const \(constant)")
        }
        if let allowed = schema["enum"]?.arrayValue, !allowed.contains(value) {
            found.append("\(path): \(value) is not in enum")
        }
        if let minimum = schema["minimum"].flatMap(number), let actual = number(value),
            actual < minimum
        {
            found.append("\(path): \(actual) is below \(minimum)")
        }
        if let object = value.objectValue {
            let properties = schema["properties"]?.objectValue ?? [:]
            for required in schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
            where object[required] == nil {
                found.append("\(path): missing required \(required)")
            }
            for (key, child) in object {
                if let property = properties[key] {
                    found += violations(of: child, against: property, path: "\(path).\(key)")
                } else if schema["additionalProperties"] == false {
                    found.append("\(path): unexpected property \(key)")
                }
            }
        }
        if let array = value.arrayValue, let items = schema["items"] {
            for (index, element) in array.enumerated() {
                found += violations(of: element, against: items, path: "\(path)[\(index)]")
            }
        }
        return found
    }

    private static func matches(_ value: Value, type: String) -> Bool {
        switch (type, value) {
        case ("object", .object), ("array", .array), ("string", .string), ("boolean", .bool),
            ("integer", .int), ("number", .int), ("number", .double), ("null", .null):
            true
        case ("integer", .double(let number)):
            number.rounded() == number
        default:
            false
        }
    }

    private static func number(_ value: Value) -> Double? {
        switch value {
        case .int(let integer): Double(integer)
        case .double(let number): number
        default: nil
        }
    }
}
