import Foundation

/// Turns a React Native inspector's console calls and uncaught exceptions into log entries.
///
/// Arguments are formatted from what the event already carries (values, `description`,
/// `preview`), never by calling back into the app: a replayed message may refer to objects the
/// runtime no longer holds, and a log read must not run code in the app.
public enum ReactNativeConsoleMapper {
    public static let maximumMessageBytes = 131_072
    public static let maximumRawBytes = 262_144

    /// An entry for `Runtime.consoleAPICalled`, or nil for the inspector's own notices.
    public static func consoleCall(_ params: Data) throws -> LogEntry? {
        let call = try JSONDecoder().decode(ConsoleCall.self, from: params)
        // The agent greets every new session ("unsupported debugging client"); it is not the app's.
        if let context = call.context, context.contains("InstanceAgent") { return nil }
        let message = call.args.map(format).joined(separator: " ")
        return LogEntry(
            raw: raw(params),
            severity: severity(call.type),
            sourceTimestamp: call.timestamp.map(timestamp),
            sourceLevel: call.type,
            message: bounded(message, maximumMessageBytes),
            tag: "javascript",
            source: .javascript,
            javascript: JavaScriptLogDetail(
                consoleType: call.type,
                isException: false,
                stack: frames(call.stackTrace)
            )
        )
    }

    /// An entry for `Runtime.exceptionThrown`.
    public static func exception(_ params: Data) throws -> LogEntry {
        let thrown = try JSONDecoder().decode(ExceptionThrown.self, from: params)
        let details = thrown.exceptionDetails
        let message = details.exception?.description ?? details.text ?? "Uncaught exception"
        return LogEntry(
            raw: raw(params),
            severity: .error,
            sourceTimestamp: thrown.timestamp.map(timestamp),
            sourceLevel: "exception",
            message: bounded(message, maximumMessageBytes),
            tag: "javascript",
            source: .javascript,
            javascript: JavaScriptLogDetail(
                consoleType: nil,
                isException: true,
                stack: frames(details.stackTrace)
            )
        )
    }

    // MARK: Formatting

    static func severity(_ type: String?) -> LogSeverity {
        switch type {
        case "error", "assert": .error
        case "warning", "warn": .warning
        case "debug", "trace": .debug
        case "log", "info", "dir", "dirxml", "table", "count", "timeEnd", "startGroup",
             "startGroupCollapsed", "endGroup", "clear", "profile", "profileEnd":
            .info
        default: .unknown
        }
    }

    static func format(_ object: RemoteObject) -> String {
        switch object.type {
        case "string":
            return object.value?.stringValue ?? ""
        case "undefined":
            return "undefined"
        case "number", "boolean", "bigint":
            return object.unserializableValue ?? object.value?.literal ?? object.description ?? object.type
        case "symbol", "function":
            return object.description ?? object.type
        default:
            if object.subtype == "null" { return "null" }
            // An error's description is its message and stack, which is what a reader wants.
            if object.subtype == "error", let description = object.description { return description }
            if let preview = object.preview { return format(preview) }
            return object.description ?? object.className ?? object.type
        }
    }

    static func format(_ preview: ObjectPreview) -> String {
        let more = preview.overflow == true ? ", …" : ""
        let properties = preview.properties ?? []
        if preview.subtype == "array" {
            return "[" + properties.map(\.shown).joined(separator: ", ") + more + "]"
        }
        let body = properties.map { "\($0.name): \($0.shown)" }.joined(separator: ", ")
        let prefix = preview.description.flatMap { $0 == "Object" ? nil : "\($0) " } ?? ""
        return prefix + "{" + body + more + "}"
    }

    static func frames(_ trace: StackTrace?) -> [JavaScriptStackFrame] {
        (trace?.callFrames ?? []).prefix(JavaScriptLogDetail.maximumFrames).map {
            JavaScriptStackFrame(
                functionName: $0.functionName,
                // The full bundle URL stays until Metro symbolicates the frame; see MetroSymbolicator.
                url: $0.url,
                // CDP numbers lines and columns from zero; people read them from one.
                line: $0.lineNumber.map { $0 + 1 },
                column: $0.columnNumber.map { $0 + 1 }
            )
        }
    }

    /// A Metro bundle URL carries a long transform query; the path is what tells frames apart.
    /// Metro writes the query as `entry.bundle//&platform=…` (no `?`), so both forms are cut.
    static func scriptPath(_ url: String) -> String {
        guard let components = URLComponents(string: url), components.host != nil else { return url }
        var path = components.path
        if let marker = path.range(of: "//&") { path = String(path[..<marker.lowerBound]) }
        return path.isEmpty ? url : path
    }

    static func timestamp(_ milliseconds: Double) -> String {
        LogSourceMerge.timestamp(Date(timeIntervalSince1970: milliseconds / 1_000))
    }

    private static func raw(_ params: Data) -> String {
        bounded(String(decoding: params, as: UTF8.self), maximumRawBytes)
    }

    private static func bounded(_ text: String, _ maximumBytes: Int) -> String {
        guard text.utf8.count > maximumBytes else { return text }
        var result = ""
        result.reserveCapacity(maximumBytes)
        for character in text {
            if result.utf8.count + character.utf8.count > maximumBytes - 3 { break }
            result.append(character)
        }
        return result + "…"
    }

    // MARK: Payloads

    struct ConsoleCall: Decodable {
        let type: String?
        let args: [RemoteObject]
        let timestamp: Double?
        let context: String?
        let stackTrace: StackTrace?
    }

    struct ExceptionThrown: Decodable {
        let timestamp: Double?
        let exceptionDetails: ExceptionDetails
    }

    struct ExceptionDetails: Decodable {
        let text: String?
        let exception: RemoteObject?
        let stackTrace: StackTrace?
    }

    struct StackTrace: Decodable {
        let callFrames: [CallFrame]
    }

    struct CallFrame: Decodable {
        let functionName: String?
        let url: String?
        let lineNumber: Int?
        let columnNumber: Int?
    }

    struct RemoteObject: Decodable {
        let type: String
        let subtype: String?
        let className: String?
        let value: JSONValue?
        let unserializableValue: String?
        let description: String?
        let preview: ObjectPreview?
    }

    struct ObjectPreview: Decodable {
        let type: String?
        let subtype: String?
        let description: String?
        let overflow: Bool?
        let properties: [PropertyPreview]?
    }

    struct PropertyPreview: Decodable {
        let name: String
        let type: String?
        let value: String?
        let subtype: String?

        var shown: String {
            if type == "string" { return "\"\(value ?? "")\"" }
            if subtype == "null" { return "null" }
            return value ?? type ?? "?"
        }
    }

    /// The JSON `value` of a remote object, kept only as far as a log line needs it.
    enum JSONValue: Decodable {
        case string(String)
        case number(Double)
        case bool(Bool)
        case null
        case other

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() { self = .null }
            else if let value = try? container.decode(Bool.self) { self = .bool(value) }
            else if let value = try? container.decode(Double.self) { self = .number(value) }
            else if let value = try? container.decode(String.self) { self = .string(value) }
            else { self = .other }
        }

        var stringValue: String? {
            if case let .string(value) = self { return value }
            return literal
        }

        var literal: String? {
            switch self {
            case let .string(value): value
            case let .number(value):
                value.rounded() == value && abs(value) < 1e15 ? String(Int64(value)) : String(value)
            case let .bool(value): value ? "true" : "false"
            case .null: "null"
            case .other: nil
            }
        }
    }
}
