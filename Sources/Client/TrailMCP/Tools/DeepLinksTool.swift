import Foundation
import MCP
import TrailClient

/// Deep links saved per application. The library is shared by every device; opening one is
/// open_url.
enum DeepLinksTool {
    fileprivate enum Operation: String, Decodable, Sendable, CaseIterable {
        case list
        case save
        case delete
    }

    private struct Arguments: Decodable, Sendable {
        let operation: Operation
        let applicationID: String
        let name: String?
        let url: String?
        let linkID: String?

        private enum CodingKeys: String, CodingKey {
            case operation, name, url
            case applicationID = "applicationId"
            case linkID = "linkId"
        }
    }

    /// Published as separate tools so each one's annotations hold for every operation it accepts.
    static func definitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client),
            into: [
                .readOnly(
                    name: "list_deep_links",
                    title: "List saved deep links",
                    description: "Lists the deep links saved for an application. Open one with open_url; save or delete with save_deep_link and delete_deep_link.",
                    operations: ["list"],
                    // links
                    outputSchema: TrailMCPToolSplitter.outputBranches(outputSchema, [0])
                ),
                .mutating(
                    name: "save_deep_link",
                    title: "Save deep link",
                    description: "Saves a deep link for an application. Open one with open_url.",
                    operations: ["save"],
                    destructive: false,
                    idempotent: true
                ),
                .mutating(
                    name: "delete_deep_link",
                    title: "Delete deep link",
                    description: "Deletes a deep link saved for an application.",
                    operations: ["delete"],
                    destructive: true,
                    idempotent: true
                ),
            ]
        )
    }

    static func unsplitDefinitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "trail_deep_links",
                    title: "Manage saved deep links",
                    description:
                        "Lists, saves, or deletes the deep links saved for an application. Open one with open_url.",
                    inputSchema: inputSchema,
                    annotations: nil,
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let decoded = try decode(arguments)
                    switch decoded.operation {
                    case .list:
                        let links = try await client.savedDeepLinks(
                            applicationID: decoded.applicationID
                        )
                        return try collection(links, text: "Read \(links.links.count) saved deep links.")
                    case .save:
                        guard let name = decoded.name, let value = decoded.url else {
                            throw TrailMCPArgumentError(message: "Deep link save requires name and url.")
                        }
                        guard let url = URL(string: value), url.scheme?.isEmpty == false else {
                            throw TrailMCPArgumentError(
                                message: "Deep link url must be absolute and include a scheme."
                            )
                        }
                        let links = try await client.saveDeepLink(
                            applicationID: decoded.applicationID,
                            name: name,
                            url: url
                        )
                        return try collection(links, text: "Saved \(name).")
                    case .delete:
                        guard let linkID = decoded.linkID else {
                            throw TrailMCPArgumentError(message: "Deep link delete requires linkId.")
                        }
                        let deletion = try await client.deleteSavedDeepLink(
                            applicationID: decoded.applicationID,
                            linkID: linkID
                        )
                        return try TrailMCPResult.success(
                            text: deletion.deleted ? "Deleted \(linkID)." : "No link \(linkID) was saved.",
                            output: deletion
                        )
                    }
                }
            )
        ]
    }

    /// Creation dates are ISO 8601 strings, as in the CLI.
    private static func collection(
        _ links: SavedDeepLinkCollection,
        text: String
    ) throws -> CallTool.Result {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let output = try JSONDecoder().decode(Value.self, from: encoder.encode(links))
        return try TrailMCPResult.success(text: text, output: output)
    }

    private static func decode(_ arguments: [String: Value]) throws -> Arguments {
        guard case .string(let rawValue)? = arguments["operation"],
            let operation = Operation(rawValue: rawValue)
        else {
            throw TrailMCPArgumentError(message: "Deep link operation must be list, save, or delete.")
        }
        let allowedKeys: Set<String> =
            switch operation {
            case .list: ["operation", "applicationId"]
            case .save: ["operation", "applicationId", "name", "url"]
            case .delete: ["operation", "applicationId", "linkId"]
            }
        return try TrailMCPArgumentDecoder.decode(
            Arguments.self,
            from: arguments,
            allowedKeys: allowedKeys
        )
    }

    private static let inputSchema: Value = {
        func branch(_ operation: Operation, _ properties: [String: Value], _ required: [String]) -> Value {
            TrailMCPSchema.object(
                properties: [
                    "operation": TrailMCPSchema.constantString(operation.rawValue),
                    "applicationId": TrailMCPSchema.string(
                        description: "Application identifier (bundle ID on iOS, package name on Android)."
                    ),
                ].merging(properties) { _, replacement in replacement },
                required: ["operation", "applicationId"] + required
            )
        }
        return TrailMCPSchema.rootOneOf([
            branch(.list, [:], []),
            branch(
                .save,
                [
                    "name": TrailMCPSchema.string(),
                    "url": TrailMCPSchema.string(description: "Absolute URL, including its scheme."),
                ],
                ["name", "url"]
            ),
            branch(.delete, ["linkId": TrailMCPSchema.string()], ["linkId"]),
        ])
    }()

    private static let outputSchema = TrailMCPSchema.rootAnyOf([
        TrailMCPSchema.object(
            properties: [
                "applicationId": TrailMCPSchema.string(),
                "links": TrailMCPSchema.array(
                    items: TrailMCPSchema.object(
                        properties: [
                            "id": TrailMCPSchema.string(),
                            "applicationId": TrailMCPSchema.string(),
                            "name": TrailMCPSchema.string(),
                            "url": TrailMCPSchema.string(),
                            "createdAt": TrailMCPSchema.string(),
                        ],
                        required: ["id", "applicationId", "name", "url", "createdAt"]
                    )
                ),
                "metadata": TrailMCPCommonSchemas.responseMetadata,
            ],
            required: ["applicationId", "links", "metadata"]
        ),
        TrailMCPSchema.object(
            properties: [
                "applicationId": TrailMCPSchema.string(),
                "linkId": TrailMCPSchema.string(),
                "deleted": TrailMCPSchema.boolean(),
                "metadata": TrailMCPCommonSchemas.responseMetadata,
            ],
            required: ["applicationId", "linkId", "deleted", "metadata"]
        ),
    ])
}
