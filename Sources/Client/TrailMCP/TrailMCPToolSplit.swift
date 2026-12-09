import MCP

/// One MCP tool carved out of a multi-operation tool: the operations it accepts and the
/// annotations that are true for every one of them.
///
/// MCP annotations describe a whole tool, so a tool that mixes reads with writes can only claim
/// the weakest of them: clients then ask for approval before every read (Codex `writes` mode) and
/// never run its reads in parallel (Claude Code). Splitting keeps each published tool honest while
/// the operations keep running through the one handler that already validates and dispatches them.
struct TrailMCPToolSplit: Sendable {
    let name: String
    let title: String
    let description: String
    let operations: [String]
    let annotations: Tool.Annotations
    /// Input properties that mean nothing to any of `operations` (flat schemas only).
    let removedProperties: Set<String>
    /// The results `operations` return, when the source's output schema is a union that also
    /// covers other operations: each tool then lists only its own results instead of repeating
    /// every result of the source (the catalog's size is the agent's context).
    let outputSchema: Value?

    init(
        name: String,
        title: String,
        description: String,
        operations: [String],
        annotations: Tool.Annotations,
        removedProperties: Set<String> = [],
        outputSchema: Value? = nil
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.operations = operations
        self.annotations = annotations
        self.removedProperties = removedProperties
        self.outputSchema = outputSchema
    }

    static func readOnly(
        name: String,
        title: String,
        description: String,
        operations: [String],
        removedProperties: Set<String> = [],
        outputSchema: Value? = nil
    ) -> TrailMCPToolSplit {
        TrailMCPToolSplit(
            name: name,
            title: title,
            description: description,
            operations: operations,
            annotations: TrailMCPToolSupport.readOnlyAnnotations(title: title),
            removedProperties: removedProperties,
            outputSchema: outputSchema
        )
    }

    static func mutating(
        name: String,
        title: String,
        description: String,
        operations: [String],
        destructive: Bool,
        idempotent: Bool,
        removedProperties: Set<String> = [],
        outputSchema: Value? = nil
    ) -> TrailMCPToolSplit {
        TrailMCPToolSplit(
            name: name,
            title: title,
            description: description,
            operations: operations,
            annotations: TrailMCPToolSupport.mutatingAnnotations(
                title: title,
                destructive: destructive,
                idempotent: idempotent
            ),
            removedProperties: removedProperties,
            outputSchema: outputSchema
        )
    }
}

enum TrailMCPToolSplitter {
    /// The results some operations return, taken from a source output schema that is a root
    /// `anyOf` of every operation's result: the branches at `indexes`, as a root `anyOf`, or as
    /// the root object itself when there is one.
    static func outputBranches(_ union: Value, _ indexes: [Int]) -> Value {
        guard case .object(let root) = union,
            case .array(let branches)? = root["anyOf"]
        else {
            preconditionFailure("Only a root anyOf output schema has per-operation branches.")
        }
        let kept = indexes.map { branches[$0] }
        if kept.count == 1, case .object(var only) = kept[0] {
            only["$schema"] = root["$schema"]
            return .object(only)
        }
        var projected = root
        projected["anyOf"] = .array(kept)
        return .object(projected)
    }

    /// Publishes `source` as `splits`. Every operation of the source belongs to exactly one split,
    /// so nothing the source could do is lost or published twice. A split with a single operation
    /// lets the caller omit the discriminator.
    ///
    /// The catalog is built from code at startup, so a split that does not match its source's
    /// schema is a programming error caught by the catalog tests, not a runtime condition.
    static func split(
        _ source: TrailMCPToolDefinition,
        discriminator: String = "operation",
        into splits: [TrailMCPToolSplit]
    ) -> [TrailMCPToolDefinition] {
        let sourceOperations = Set(operations(in: source.tool.inputSchema, discriminator: discriminator))
        let published = splits.flatMap(\.operations)
        precondition(
            Set(published) == sourceOperations && published.count == sourceOperations.count,
            "\(source.tool.name) splits must cover each of \(sourceOperations.sorted()) exactly once; got \(published)"
        )

        return splits.map { split in
            let accepted = split.operations
            let sourceHandler = source.handler
            let name = split.name
            let removed = split.removedProperties
            return TrailMCPToolDefinition(
                tool: Tool(
                    name: split.name,
                    title: split.title,
                    description: split.description,
                    inputSchema: projectedSchema(
                        source.tool.inputSchema,
                        discriminator: discriminator,
                        operations: accepted,
                        removedProperties: split.removedProperties
                    ),
                    annotations: split.annotations,
                    outputSchema: split.outputSchema ?? source.tool.outputSchema
                ),
                handler: { arguments in
                    var arguments = arguments
                    // A property this tool does not publish is unknown here, even though the
                    // shared handler of the source tool would accept it for another operation.
                    if let extra = removed.intersection(arguments.keys).sorted().first {
                        throw TrailMCPArgumentError(message: "Unknown argument: \(extra).")
                    }
                    if accepted.count == 1, arguments[discriminator] == nil {
                        arguments[discriminator] = .string(accepted[0])
                    }
                    guard case .string(let operation)? = arguments[discriminator],
                        accepted.contains(operation)
                    else {
                        throw TrailMCPArgumentError(
                            message:
                                "\(name) \(discriminator) must be one of: \(accepted.joined(separator: ", "))."
                        )
                    }
                    return try await sourceHandler(arguments)
                }
            )
        }
    }

    /// The operations a tool's input schema accepts: either the `const` discriminator of each
    /// root `oneOf`/`anyOf` branch, or the `enum` of a flat schema's discriminator property.
    static func operations(in schema: Value, discriminator: String) -> [String] {
        guard case .object(let root) = schema else { return [] }
        if let branches = root["oneOf"] ?? root["anyOf"], case .array(let values) = branches {
            return values.flatMap { branchOperations($0, discriminator: discriminator) }
        }
        return branchOperations(schema, discriminator: discriminator)
    }

    private static func branchOperations(_ branch: Value, discriminator: String) -> [String] {
        guard case .object(let fields) = branch,
            case .object(let properties)? = fields["properties"],
            case .object(let property)? = properties[discriminator]
        else { return [] }
        if case .string(let constant)? = property["const"] {
            return [constant]
        }
        if case .array(let values)? = property["enum"] {
            return values.compactMap { value in
                if case .string(let string) = value { return string }
                return nil
            }
        }
        return []
    }

    static func projectedSchema(
        _ schema: Value,
        discriminator: String,
        operations: [String],
        removedProperties: Set<String>
    ) -> Value {
        guard case .object(var root) = schema else {
            preconditionFailure("Tool input schemas are JSON objects.")
        }
        let combinator = root["oneOf"] != nil ? "oneOf" : (root["anyOf"] != nil ? "anyOf" : nil)
        if let combinator, case .array(let branches)? = root[combinator] {
            precondition(removedProperties.isEmpty, "Branch schemas already scope properties per operation.")
            let kept = branches.filter { branch in
                branchOperations(branch, discriminator: discriminator).contains(where: operations.contains)
            }
            if kept.count == 1, case .object(var only) = kept[0] {
                if operations.count == 1 {
                    only = optionalDiscriminator(only, discriminator: discriminator)
                }
                only["$schema"] = root["$schema"]
                return .object(only)
            }
            root[combinator] = .array(kept)
            return .object(root)
        }

        guard case .object(var properties)? = root["properties"] else {
            preconditionFailure("A flat tool schema declares its discriminator in properties.")
        }
        for property in removedProperties {
            properties.removeValue(forKey: property)
        }
        if case .object(var property)? = properties[discriminator] {
            if operations.count == 1 {
                property.removeValue(forKey: "enum")
                property["const"] = .string(operations[0])
            } else {
                property["enum"] = .array(operations.map(Value.string))
            }
            properties[discriminator] = .object(property)
        }
        root["properties"] = .object(properties)
        if case .array(let required)? = root["required"] {
            root["required"] = .array(
                required.filter { value in
                    guard case .string(let key) = value else { return true }
                    if removedProperties.contains(key) { return false }
                    return !(operations.count == 1 && key == discriminator)
                }
            )
        }
        return .object(root)
    }

    private static func optionalDiscriminator(
        _ object: [String: Value],
        discriminator: String
    ) -> [String: Value] {
        var object = object
        if case .array(let required)? = object["required"] {
            object["required"] = .array(required.filter { $0 != .string(discriminator) })
        }
        return object
    }
}

extension TrailMCPToolSplitter {
    /// Splits the single definition a tool type builds.
    static func split(
        only definitions: [TrailMCPToolDefinition],
        discriminator: String = "operation",
        into splits: [TrailMCPToolSplit]
    ) -> [TrailMCPToolDefinition] {
        precondition(definitions.count == 1, "A split source is exactly one tool.")
        return split(definitions[0], discriminator: discriminator, into: splits)
    }
}
