import MCP
import TrailClient

enum BiometricsTool {
    fileprivate enum Operation: String, Decodable, Sendable {
        case prompt
        case enrollment
        case setEnrollment = "set_enrollment"
        case respond
    }

    private struct Arguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let enrolled: Bool?
        let outcome: BiometricMatchOutcome?

        private enum CodingKeys: String, CodingKey {
            case operation
            case deviceID = "deviceId"
            case enrolled
            case outcome
        }
    }

    /// Published as separate tools so each one's annotations hold for every operation it accepts.
    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client, environmentDeviceID: environmentDeviceID),
            into: [
                .readOnly(
                    name: "get_biometrics",
                    title: "Get biometrics",
                    description: "Reads the biometric state of a device: prompt (the biometric prompt on screen) or enrollment (whether a biometric is enrolled). Change it with set_biometric_enrollment or respond_biometric_prompt.",
                    operations: ["prompt", "enrollment"],
                    // prompt, enrollment
                    outputSchema: TrailMCPToolSplitter.outputBranches(BiometricsSchemas.output, [0, 1])
                ),
                .mutating(
                    name: "set_biometric_enrollment",
                    title: "Set biometric enrollment",
                    description: "Enrolls or removes the device's biometric (set_enrollment).",
                    operations: ["set_enrollment"],
                    destructive: false,
                    idempotent: true,
                    // enrollment
                    outputSchema: TrailMCPToolSplitter.outputBranches(BiometricsSchemas.output, [1])
                ),
                .mutating(
                    name: "respond_biometric_prompt",
                    title: "Respond to biometric prompt",
                    description: "Answers the biometric prompt on screen with a match or non-match (respond). A prompt with purpose enrollment is the device's Settings enrolling a fingerprint (the user enrolling by hand): match touches the sensor once per call, repeat until Settings finishes; non-match does not apply.",
                    operations: ["respond"],
                    destructive: false,
                    idempotent: false,
                    // match
                    outputSchema: TrailMCPToolSplitter.outputBranches(BiometricsSchemas.output, [2])
                ),
            ]
        )
    }

    static func unsplitDefinitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "trail_biometrics",
                    title: "Manage biometrics",
                    description:
                        "Reads biometric prompt or enrollment state and changes device biometric state. A prompt with purpose enrollment is the device's Settings enrolling a fingerprint (the user enrolling by hand): match touches the sensor once per call, repeat until Settings finishes; non-match does not apply.",
                    inputSchema: BiometricsSchemas.input,
                    annotations: nil,
                    outputSchema: BiometricsSchemas.output
                ),
                handler: { arguments in
                    let decoded = try decode(arguments)
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )

                    switch decoded.operation {
                    case .prompt:
                        let output = try await client.detectBiometricPrompt(deviceID: deviceID)
                        return try TrailMCPResult.success(
                            text: "Read biometric prompt state.",
                            output: output
                        )
                    case .enrollment:
                        let output = try await client.biometricEnrollment(deviceID: deviceID)
                        return try TrailMCPResult.success(
                            text: "Read biometric enrollment state.",
                            output: output
                        )
                    case .setEnrollment:
                        guard let enrolled = decoded.enrolled else {
                            throw TrailMCPArgumentError(
                                message: "Biometric set_enrollment requires enrolled."
                            )
                        }
                        let output = try await client.setBiometricEnrollment(
                            deviceID: deviceID,
                            enrolled: enrolled
                        )
                        return try TrailMCPResult.success(
                            text: "Set biometric enrollment state.",
                            output: output
                        )
                    case .respond:
                        guard let outcome = decoded.outcome else {
                            throw TrailMCPArgumentError(
                                message: "Biometric respond requires outcome."
                            )
                        }
                        let output = try await client.respondToBiometricPrompt(
                            deviceID: deviceID,
                            outcome: outcome
                        )
                        return try TrailMCPResult.success(
                            text: "Responded to biometric prompt.",
                            output: output
                        )
                    }
                }
            )
        ]
    }

    private static func decode(_ arguments: [String: Value]) throws -> Arguments {
        let operation = try operation(in: arguments)
        let allowedKeys: Set<String> =
            switch operation {
            case .prompt, .enrollment:
                ["operation", "deviceId"]
            case .setEnrollment:
                ["operation", "deviceId", "enrolled"]
            case .respond:
                ["operation", "deviceId", "outcome"]
            }

        return try TrailMCPArgumentDecoder.decode(
            Arguments.self,
            from: arguments,
            allowedKeys: allowedKeys
        )
    }

    private static func operation(in arguments: [String: Value]) throws -> Operation {
        guard case .string(let rawValue)? = arguments["operation"],
            let operation = Operation(rawValue: rawValue)
        else {
            throw TrailMCPArgumentError(
                message:
                    "Biometric operation must be prompt, enrollment, set_enrollment, or respond."
            )
        }
        return operation
    }
}

private enum BiometricsSchemas {
    static let input = TrailMCPSchema.rootOneOf([
        operationInput(.prompt),
        operationInput(.enrollment),
        operationInput(
            .setEnrollment,
            properties: ["enrolled": TrailMCPSchema.boolean()],
            required: ["enrolled"]
        ),
        operationInput(
            .respond,
            properties: [
                "outcome": TrailMCPSchema.string(enum: [
                    BiometricMatchOutcome.match.rawValue,
                    BiometricMatchOutcome.nonMatch.rawValue,
                ])
            ],
            required: ["outcome"]
        ),
    ])

    static let output = TrailMCPSchema.rootAnyOf([
        promptOutput,
        enrollmentOutput,
        matchOutput,
    ])

    private static let promptOutput = TrailMCPSchema.object(
        properties: baseProperties.merging([
            "active": TrailMCPSchema.boolean(),
            "modality": TrailMCPSchema.string(
                enum: BiometricModality.allCases.map(\.rawValue)
            ),
            "anchor": normalizedRect,
            "purpose": TrailMCPSchema.string(
                enum: BiometricPromptPurpose.allCases.map(\.rawValue)
            ),
        ]) { _, replacement in replacement },
        required: baseRequired + ["active", "modality"]
    )

    private static let enrollmentOutput = TrailMCPSchema.object(
        properties: baseProperties.merging([
            "enrolled": TrailMCPSchema.boolean(),
            // The device's sensor; absent when unknown.
            "sensor": TrailMCPSchema.string(
                enum: BiometricModality.allCases.map(\.rawValue)
            ),
        ]) { _, replacement in replacement },
        required: baseRequired + ["enrolled"]
    )

    private static let matchOutput = TrailMCPSchema.object(
        properties: baseProperties.merging([
            "outcome": TrailMCPSchema.string(enum: [
                BiometricMatchOutcome.match.rawValue,
                BiometricMatchOutcome.nonMatch.rawValue,
            ])
        ]) { _, replacement in replacement },
        required: baseRequired + ["outcome"]
    )

    private static let baseProperties: [String: Value] = [
        // The biometric result models use synthesized CodingKeys for these properties.
        "deviceID": TrailMCPSchema.string(),
        "sessionID": TrailMCPSchema.string(),
        "generation": TrailMCPSchema.integer(minimum: 0),
        "metadata": TrailMCPCommonSchemas.responseMetadata,
    ]

    private static let baseRequired = ["deviceID", "sessionID", "generation", "metadata"]

    private static let normalizedRect = TrailMCPSchema.object(
        properties: [
            "x": TrailMCPSchema.number(),
            "y": TrailMCPSchema.number(),
            "width": TrailMCPSchema.number(),
            "height": TrailMCPSchema.number(),
        ],
        required: ["x", "y", "width", "height"]
    )

    private static func operationInput(
        _ operation: BiometricsTool.Operation,
        properties: [String: Value] = [:],
        required: [String] = []
    ) -> Value {
        TrailMCPSchema.object(
            properties: TrailMCPToolSupport.inputProperties(
                [
                    "operation": TrailMCPSchema.constantString(operation.rawValue)
                ].merging(properties) { _, replacement in replacement }),
            required: ["operation"] + required
        )
    }
}
