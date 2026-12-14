import Foundation
import TrailAPITypes

/// Reads `{"fill": {"query": "@e3", "text": "Ada"}}`: one tool key with the arguments of that MCP tool,
/// plus the optional step keys `title` and `timeout`. Every check that does not need the device
/// happens here, so a bad step refuses the whole plan before anything runs.
package enum ToolCallDecoder {
    /// The keys a step may carry beside its tool.
    package static let stepKeys: Set<String> = ["title", "timeout"]

    /// The tools a plan can call, in the catalog's order.
    package static var toolNames: [String] { ToolSpec.all.map(\.name) }

    /// The argument keys `tool` takes; nil for a tool a plan cannot call.
    package static func argumentKeys(of tool: String) -> Set<String>? {
        ToolSpec.named(tool)?.keys
    }

    /// The arguments a batch lets `${NAME}` fill: text typed into the app and the query that finds a
    /// field. In a URL or launch arguments the value could leave the device.
    package static let batchVariableArguments: Set<String> = ["text", "query"]

    /// Decodes one step. `values` are the `${NAME}` values; a name without one is refused, and so is
    /// a name in an argument outside `variableArguments` when it is set.
    package static func decode(
        _ step: [String: ToolCallValue],
        index: Int,
        values: [String: String],
        variableArguments: Set<String>? = nil
    ) throws(ToolCallError) -> ToolCallStep {
        if step["id"] != nil {
            throw ToolCallError(step: index, tool: nil, field: "id", message: "A step has no id: name the element inside query and the step with title.")
        }
        let toolKeys = step.keys.filter { !stepKeys.contains($0) }.sorted()
        guard toolKeys.count == 1, let name = toolKeys.first else {
            let message = toolKeys.isEmpty
                ? "A step needs one tool key, like {\"tap\": {...}}."
                : "A step has one tool key; found \(toolKeys.joined(separator: ", "))."
            throw ToolCallError(step: index, tool: nil, message: message)
        }
        guard let spec = ToolSpec.named(name) else {
            throw ToolCallError(
                step: index,
                tool: name,
                message: "\(name) cannot run in a batch. Tools: \(toolNames.joined(separator: ", "))."
            )
        }
        var reader = StepReader(step: index, tool: name, values: values)
        let title = try reader.text(step["title"], field: "title")
        let timeout = try step["timeout"].map { value throws(ToolCallError) in
            try reader.duration(value, field: "timeout")
        }
        let arguments: [String: ToolCallValue]
        switch step[name] {
        case nil, .null?:
            arguments = [:]
        case let .object(object)?:
            arguments = object
        case let other?:
            throw reader.error(field: nil, "The arguments of \(name) are an object; found \(other.typeName).")
        }
        let unknown = Set(arguments.keys).subtracting(spec.keys).sorted()
        if let first = unknown.first {
            let hint = Self.surfaceKeys.contains(first)
                ? " The batch sets it once for every step."
                : " \(name) takes: \(spec.keys.sorted().joined(separator: ", "))."
            throw reader.error(field: first, "Unknown argument \(first).\(hint)")
        }
        let summary = spec.summary(arguments)
        reader.stepTimeout = timeout
        if let variableArguments {
            for (key, value) in arguments where !variableArguments.contains(key) {
                if let name = value.strings.lazy.flatMap(ToolCallVariables.names(in:)).first {
                    throw reader.error(field: key, "${\(name)} goes only in \(variableArguments.sorted().joined(separator: " or ")), never in \(key).")
                }
            }
        }
        let resolved = try reader.substitute(arguments)
        let call = try spec.build(&reader, resolved)
        return ToolCallStep(
            index: index,
            tool: name,
            title: title,
            timeoutMilliseconds: timeout,
            summary: summary,
            call: call,
            variables: reader.used
        )
    }

    /// Arguments a single call takes that a plan sets once: refused in a step with a pointer.
    static let surfaceKeys: Set<String> = ["deviceId", "actionId", "format"]
}

// MARK: Reading arguments

struct StepReader {
    let step: Int
    let tool: String
    let values: [String: String]
    private(set) var used: Set<String> = []
    /// The step's `timeout`: a wait or assertion without its own `timeoutMilliseconds` takes it.
    var stepTimeout: Int?

    init(step: Int, tool: String, values: [String: String]) {
        self.step = step
        self.tool = tool
        self.values = values
    }

    func error(field: String?, _ message: String) -> ToolCallError {
        ToolCallError(step: step, tool: tool, field: field, message: message)
    }

    mutating func substitute(_ arguments: [String: ToolCallValue]) throws(ToolCallError) -> [String: ToolCallValue] {
        var result: [String: ToolCallValue] = [:]
        for (key, value) in arguments {
            do {
                result[key] = try value.mapStrings { text in try resolve(text) }
            } catch let error as ToolCallError {
                throw error
            } catch {
                throw self.error(field: key, "\(error)")
            }
        }
        return result
    }

    /// Replaces each `${NAME}` (`NAME` in UPPER_SNAKE_CASE); any other `$` stays as written.
    mutating func resolve(_ text: String) throws(ToolCallError) -> String {
        var output = ""
        var index = text.startIndex
        while index < text.endIndex {
            if text[index...].hasPrefix("${"), let close = text[index...].firstIndex(of: "}") {
                let name = String(text[text.index(index, offsetBy: 2) ..< close])
                if ToolCallVariables.isName(name) {
                    guard let value = values[name] else {
                        throw error(field: nil, "No value for ${\(name)}.")
                    }
                    used.insert(name)
                    output += value
                    index = text.index(after: close)
                    continue
                }
            }
            output.append(text[index])
            index = text.index(after: index)
        }
        return output
    }

    func text(_ value: ToolCallValue?, field: String) throws(ToolCallError) -> String? {
        switch value {
        case nil, .null?: return nil
        case let .string(text)? where !text.isEmpty: return text
        case let other?: throw error(field: field, "\(field) is non-empty text; found \(other.typeName).")
        }
    }

    func bool(_ value: ToolCallValue?, field: String) throws(ToolCallError) -> Bool? {
        switch value {
        case nil, .null?: return nil
        case let .bool(flag)?: return flag
        case let other?: throw error(field: field, "\(field) is true or false; found \(other.typeName).")
        }
    }

    func integer(_ value: ToolCallValue?, field: String) throws(ToolCallError) -> Int? {
        switch value {
        case nil, .null?: return nil
        case let .integer(number)?: return number
        case let .number(number)? where number.rounded() == number && abs(number) < 1e15: return Int(number)
        case let other?: throw error(field: field, "\(field) is a whole number; found \(other.typeName).")
        }
    }

    /// `500ms`, `5s`, `1.5s` or a number of milliseconds; 1 ms to 60 s.
    func duration(_ value: ToolCallValue, field: String) throws(ToolCallError) -> Int {
        let milliseconds: Double?
        switch value {
        case let .integer(number): milliseconds = Double(number)
        case let .string(text):
            if text.hasSuffix("ms"), let number = Double(text.dropLast(2)) {
                milliseconds = number
            } else if text.hasSuffix("s"), let number = Double(text.dropLast()) {
                milliseconds = number * 1000
            } else {
                milliseconds = nil
            }
        default: milliseconds = nil
        }
        guard let milliseconds, milliseconds.isFinite, milliseconds >= 1, milliseconds <= 60_000 else {
            throw error(field: field, "\(field) is a duration from 1ms to 60s, like 500ms or 5s.")
        }
        return Int(milliseconds.rounded())
    }

    /// An element query: an object of the query keys, or text (`@e3` names a snapshot's element, any
    /// other text is the element's `value`, like the CLI's argument).
    func query(_ value: ToolCallValue?, field: String) throws(ToolCallError) -> ToolCallValue? {
        switch value {
        case nil, .null?:
            return nil
        case let .string(text)?:
            guard !text.isEmpty else { throw error(field: field, "\(field) is not empty.") }
            return .object(ToolCallVariables.isElementReference(text) ? ["elementId": .string(text)] : ["value": .string(text)])
        case let .object(object)?:
            let allowed = ToolCallVariables.queryKeys
            if let unknown = Set(object.keys).subtracting(allowed).sorted().first {
                throw error(field: "\(field).\(unknown)", "Unknown query key \(unknown). Keys: \(allowed.sorted().joined(separator: ", ")).")
            }
            guard !object.isEmpty else { throw error(field: field, "\(field) needs at least one key.") }
            return .object(object)
        case let other?:
            throw error(field: field, "\(field) is text or an object; found \(other.typeName).")
        }
    }

    /// Decodes `value` as the wire type the single call would send.
    func wire<Wire: Decodable>(_ type: Wire.Type, _ value: ToolCallValue, field: String?) throws(ToolCallError) -> Wire {
        do {
            let data = try JSONEncoder().encode(value)
            return try JSONDecoder().decode(Wire.self, from: data)
        } catch let decoding as DecodingError {
            throw error(field: field, Self.explain(decoding, tool: tool))
        } catch {
            throw self.error(field: field, "The arguments do not fit \(tool).")
        }
    }

    private static func explain(_ error: DecodingError, tool: String) -> String {
        let unfit = "A value is not one \(tool) accepts: check each argument against the \(tool) tool."
        switch error {
        case let .keyNotFound(key, _):
            return "Missing argument \(key.stringValue)."
        case let .typeMismatch(_, context), let .valueNotFound(_, context), let .dataCorrupted(context):
            return context.codingPath.isEmpty
                ? unfit
                : "Bad value at \(context.codingPath.map(\.stringValue).joined(separator: "."))."
        @unknown default:
            return unfit
        }
    }
}

/// `${NAME}` rules shared by the batch and the scenario file.
package enum ToolCallVariables {
    /// `UPPER_SNAKE_CASE`, starting with a letter.
    package static func isName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, ("A" ... "Z").contains(first) else { return false }
        return name.unicodeScalars.allSatisfy { ("A" ... "Z").contains($0) || ("0" ... "9").contains($0) || $0 == "_" }
    }

    /// The names a text uses, in order.
    package static func names(in text: String) -> [String] {
        var names: [String] = []
        var rest = text[...]
        while let start = rest.range(of: "${") {
            rest = rest[start.upperBound...]
            guard let close = rest.firstIndex(of: "}") else { break }
            let name = String(rest[..<close])
            if isName(name) { names.append(name) }
            rest = rest[rest.index(after: close)...]
        }
        return names
    }

    /// The names every string of a step uses, tool and step keys included.
    package static func names(in step: [String: ToolCallValue]) -> Set<String> {
        Set(ToolCallValue.object(step).strings.flatMap { names(in: $0) })
    }

    /// The keys an element query takes, in a batch step and in `assert_element` alike.
    package static let queryKeys: Set<String> = ["value", "label", "accessibilityIdentifier", "role", "index", "elementId"]

    /// `@e23`: the reference a snapshot printed for an element.
    package static func isElementReference(_ text: String) -> Bool {
        text.count > 2 && text.hasPrefix("@e") && text.dropFirst(2).allSatisfy { $0.isASCII && $0.isWholeNumber }
    }
}

/// The `${NAME}` names a step uses, in order, once each.
package enum TrailToolCallVariableNames {
    package static func names(in step: [String: ToolCallValue]) -> [String] {
        var names: [String] = []
        for text in ToolCallValue.object(step).strings {
            for name in ToolCallVariables.names(in: text) where !names.contains(name) { names.append(name) }
        }
        return names
    }
}
