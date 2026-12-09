import MCP
import TrailClient

/// `get_device_frame` and `repair_device_frame`: why a device's configuration has, or lacks, its physical frame, and the
/// repair, the same as `trail devices frame`. Only `apply: true` writes (the CLI's `--apply`).
enum DeviceFrameTool {
    private enum Operation: String, CaseIterable {
        case diagnose
        case repair
    }

    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client, environmentDeviceID: environmentDeviceID),
            into: [
                .readOnly(
                    name: "get_device_frame",
                    title: "Get the device frame",
                    description: "Why a device's configuration has, or lacks, its physical frame: the state of the AVD's config.ini (available, frameDisabled, skinNotDeclared, skinPathMissing, noHardwareProfile, configUnreadable) and either repair (the config.ini lines Trail would write) or unrepairableReason (skinNotOnThisMac: no art for that hardware profile). When repair is present, Trail already shows the frame from that skin; only the Android Emulator's own window lacks it. Fix it with repair_device_frame.",
                    operations: ["diagnose"],
                    removedProperties: ["apply"]
                ),
                .mutating(
                    name: "repair_device_frame",
                    title: "Repair the device frame",
                    description: "Plans the frame repair, or with apply true carries it out: copies Android Studio's art (downloaded from AOSP, pinned and hash-checked) to skinPath, copies config.ini beside itself (backupPath) and writes the skin lines; the Emulator's window shows the frame on its next boot. It writes a file of the user's, so apply only when the user asked for the repair. Read the state first with get_device_frame.",
                    operations: ["repair"],
                    destructive: false,
                    idempotent: true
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
                    name: "get_device_frame",
                    title: "Device frame",
                    description: "Why a device's configuration has, or lacks, its physical frame, and the repair. diagnose (read-only): the state of the AVD's config.ini (available, frameDisabled, skinNotDeclared — an Android Virtual Device made by avdmanager has no skin lines —, skinPathMissing, noHardwareProfile, configUnreadable) and either repair (the config.ini lines Trail would write) or unrepairableReason (skinNotOnThisMac: no art for that hardware profile, neither local nor in Android Studio's public art). A repair with artSource first copies Android Studio's art (downloaded from AOSP, pinned and hash-checked) to skinPath. When repair is present, Trail already shows the frame from that skin without writing anything; only the Android Emulator's own window lacks it. repair: without apply it only returns the plan; with apply true it copies config.ini beside itself (backupPath) and writes the skin lines, and the Emulator's window shows the frame on its next boot. It writes a file of the user's, so apply only when the user asked for the repair.",
                    inputSchema: inputSchema,
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Device frame",
                        destructive: false,
                        idempotent: true
                    ),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: ["deviceId", "operation", "apply"]
                    )
                    guard let operation = Operation(rawValue: decoded.operation) else {
                        throw TrailMCPArgumentError(message: "operation must be diagnose or repair.")
                    }
                    if operation == .diagnose, decoded.apply != nil {
                        throw TrailMCPArgumentError(message: "apply applies only to operation repair.")
                    }
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )
                    switch operation {
                    case .diagnose:
                        let report = try await client.diagnoseDeviceFrame(deviceID: deviceID)
                        return try TrailMCPResult.success(
                            text: summary(report.diagnosis),
                            output: Output(diagnosis: report.diagnosis, metadata: report.metadata)
                        )
                    case .repair:
                        let report = try await client.repairDeviceFrame(
                            deviceID: deviceID,
                            confirm: decoded.apply ?? false
                        )
                        return try TrailMCPResult.success(
                            text: summary(report),
                            output: Output(
                                diagnosis: report.diagnosis,
                                applied: report.applied,
                                backupPath: report.backupPath,
                                metadata: report.metadata
                            )
                        )
                    }
                }
            )
        ]
    }

    static func summary(_ diagnosis: DeviceShellFrameDiagnosis) -> String {
        switch (diagnosis.state, diagnosis.repair, diagnosis.unrepairableReason) {
        case (.available, _, _):
            "\(diagnosis.deviceID) has its frame."
        case (.frameDisabled, _, _):
            "\(diagnosis.deviceID) has its frame turned off in the AVD's settings; Trail leaves it off."
        case let (state, plan?, _):
            plan.artSource == nil
                ? "\(diagnosis.deviceID): Trail shows its frame from \(plan.skinPath); the Emulator's window has none (\(state.rawValue)); repairable: apply writes \(plan.lines.count) lines to \(plan.configPath)."
                : "\(diagnosis.deviceID): Trail shows its frame once Android Studio's art is downloaded (on demand, offline it stays frameless); the Emulator's window has none (\(state.rawValue)); repairable: apply copies the art to \(plan.skinPath) and writes \(plan.lines.count) lines to \(plan.configPath)."
        case let (state, nil, reason):
            "\(diagnosis.deviceID) has no frame (\(state.rawValue)); not repairable here (\(reason?.rawValue ?? "unknown"))."
        }
    }

    static func summary(_ report: DeviceShellFrameRepairReport) -> String {
        if report.applied {
            return "Repaired \(report.diagnosis.deviceID): the Emulator's window shows the frame on its next boot. Backup: \(report.backupPath ?? "")."
        }
        if report.diagnosis.repair != nil {
            return summary(report.diagnosis) + " Nothing written (apply was not true)."
        }
        return summary(report.diagnosis) + " Nothing written."
    }

    private struct Arguments: Decodable, Sendable {
        let deviceID: String?
        let operation: String
        let apply: Bool?

        private enum CodingKeys: String, CodingKey {
            case deviceID = "deviceId"
            case operation
            case apply
        }
    }

    private struct Output: Codable, Sendable {
        let diagnosis: DeviceShellFrameDiagnosis
        var applied: Bool?
        var backupPath: String?
        let metadata: ResponseMetadata
    }

    private static var inputSchema: Value {
        TrailMCPSchema.rootObject(
            properties: TrailMCPToolSupport.inputProperties([
                "operation": TrailMCPSchema.string(enum: Operation.allCases.map(\.rawValue)),
                "apply": TrailMCPSchema.boolean(
                    description: "repair only: true writes (after a backup); omitted or false returns the plan."
                ),
            ]),
            required: ["operation"]
        )
    }

    private static var outputSchema: Value {
        TrailMCPSchema.rootObject(
            properties: [
                "diagnosis": DaemonTool.shellFrameDiagnosis,
                "applied": TrailMCPSchema.boolean(),
                "backupPath": TrailMCPSchema.string(),
                "metadata": TrailMCPCommonSchemas.responseMetadata,
            ],
            required: ["diagnosis", "metadata"]
        )
    }
}
