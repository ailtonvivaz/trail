import Foundation
import TrailHost
import MCP
import TrailClient
import TrailInstallation

/// Platform setup over MCP: the same document, plan, job and consent rule as `trail setup` and the
/// Desktop's platform row. Three tools by risk: `get_platform_setup` reads, `start_platform_setup`
/// downloads (returns at once with the job; the agent follows it with `get_platform_setup`) and
/// `cancel_platform_setup` interrupts a running job another client may be watching.
enum SetupTool {
    enum Operation: String, Decodable, CaseIterable, Sendable {
        case status
        case catalog
        case license
        case detect
    }

    struct GetArguments: Decodable, Sendable {
        let operation: Operation
        let platform: DevicePlatform?
        let id: String?
    }

    struct StartArguments: Decodable, Sendable {
        let platform: DevicePlatform?
        let confirm: Bool?
        let build: String?
        let model: String?
        let acceptLicenses: [String]?
        let systemVersion: String?
        let name: String?
        let components: [String]?
    }

    struct CancelArguments: Decodable, Sendable {
        let platform: DevicePlatform?
    }

    /// What the tools need from the client, so tests can drive them without a daemon.
    struct Operations: Sendable {
        var snapshot: @Sendable () async throws -> TrailPlatformSetupSnapshot
        /// Platform, confirm, build, model, accepted license ids, system version, device name, components.
        var start: @Sendable (DevicePlatform, Bool, String?, String?, [String], String?, String?, [String]) async throws -> TrailPlatformSetupJob
        var license: @Sendable (DevicePlatform, String) async throws -> TrailPlatformSetupLicenseText
        var cancel: @Sendable (DevicePlatform) async throws -> TrailPlatformSetupJob?
        var detect: @Sendable () async throws -> TrailPlatformSetupSnapshot

        init(
            snapshot: @escaping @Sendable () async throws -> TrailPlatformSetupSnapshot,
            start: @escaping @Sendable (DevicePlatform, Bool, String?, String?, [String], String?, String?, [String]) async throws -> TrailPlatformSetupJob,
            license: @escaping @Sendable (DevicePlatform, String) async throws -> TrailPlatformSetupLicenseText,
            cancel: @escaping @Sendable (DevicePlatform) async throws -> TrailPlatformSetupJob?,
            detect: @escaping @Sendable () async throws -> TrailPlatformSetupSnapshot
        ) {
            self.snapshot = snapshot
            self.start = start
            self.license = license
            self.cancel = cancel
            self.detect = detect
        }

        init(client: any TrailMCPClient) {
            self.init(
                snapshot: { try await client.platformSetup() },
                start: {
                    try await client.startPlatformSetup(
                        platform: $0, confirm: $1, build: $2, model: $3, acceptedLicenses: $4, systemVersion: $5,
                        deviceName: $6, components: $7
                    )
                },
                license: { try await client.platformSetupLicense(platform: $0, id: $1) },
                cancel: { try await client.cancelPlatformSetup(platform: $0) },
                detect: { try await client.detectPlatformSetup() }
            )
        }
    }

    /// The structured answer of every tool; only the fields the call fills are present.
    struct Answer: Codable, Sendable, Equatable {
        /// `status`, `catalog`, `license`, `detect`, `start` or `cancel`.
        var operation: String
        /// `start`: a job runs now (new or joined).
        var started: Bool?
        /// `start` without `confirm`: nothing ran; repeat with `confirm: true` after the person agreed.
        var confirmationRequired: Bool?
        /// `start`: licenses are still to accept (ids in `platforms[].licenses`).
        var licenseRequired: Bool?
        var message: String?
        var platforms: [TrailPlatformSetupEntry]?
        var disk: TrailPlatformSetupDisk?
        var job: TrailPlatformSetupJob?
        /// `license`: the text to show the person before they accept.
        var license: TrailPlatformSetupLicenseText?
    }

    static let getAllowedKeys: Set<String> = ["operation", "platform", "id"]
    static let startAllowedKeys: Set<String> = ["platform", "confirm", "build", "model", "acceptLicenses", "systemVersion", "name", "components"]
    static let cancelAllowedKeys: Set<String> = ["platform"]

    static func definitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        let operations = Operations(client: client)
        let platformSchema = TrailMCPSchema.string(enum: DevicePlatform.allCases.map(\.rawValue))
        return [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "get_platform_setup",
                    title: "Get platform setup",
                    description:
                        "Same as `trail setup status|catalog|license|detect`. `status`: what each platform needs before it has a device (state codes, plan, running job, free disk); also how to follow a running job. `catalog` (needs `platform`): the models and systems a new device can be made from (installed, download size, unsupported reason). `license` (needs `platform`, `id`): the text of a license listed in `status`; show it, and pass the ids the person accepts as `acceptLicenses` to start_platform_setup. `detect` checks the host again now and returns the fresh status. Change things with start_platform_setup and cancel_platform_setup.",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: [
                            "operation": TrailMCPSchema.string(enum: Operation.allCases.map(\.rawValue)),
                            "platform": platformSchema,
                            "id": TrailMCPSchema.string(description: "License id (license)."),
                        ],
                        required: ["operation"]
                    ),
                    annotations: TrailMCPToolSupport.readOnlyAnnotations(title: "Get platform setup"),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let result = try await get(arguments, operations: operations)
                    return try TrailMCPResult.success(text: summary(result), output: TrailMCPResult.isoDated(result))
                }
            ),
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "start_platform_setup",
                    title: "Start platform setup",
                    description:
                        "Same as `trail setup start`. Downloads and installs the iOS Simulator runtime and creates a simulator (or the Android system image and AVD) as a daemon job; needs `platform`. It downloads gigabytes, so ask the person first; without `confirm: true` it only returns the plan. It returns at once: follow the job with get_platform_setup (`status`). A second start joins the running job; stop it with cancel_platform_setup. `model`, `systemVersion` and/or `name` add one more device of that combination even when the platform is ready (downloads the system first when it is not installed); `model` is an id from the `catalog` of get_platform_setup (iOS device type, Android profile); iOS picks the system with `build` or `systemVersion` (a catalog version), Android with `systemVersion` (an API level). For a real Android device on a Mac without adb pass `components: [\"platform-tools\"]`: downloads only adb. Licenses listed in `status` need the person's OK: read them with get_platform_setup (`license`) and pass the accepted ids as `acceptLicenses`.",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: [
                            "platform": platformSchema,
                            "confirm": TrailMCPSchema.boolean(description: "The person agreed to the download."),
                            "build": TrailMCPSchema.string(description: "Runtime build to install."),
                            "model": TrailMCPSchema.string(description: "Device type ID of the simulator to create."),
                            "acceptLicenses": TrailMCPSchema.array(
                                items: TrailMCPSchema.string(),
                                description: "License ids the person accepted."
                            ),
                            "systemVersion": TrailMCPSchema.string(description: "System version to set up: an iOS version or an Android API level from the catalog."),
                            "name": TrailMCPSchema.string(description: "Name of the device to create; default: the model's name."),
                            "components": TrailMCPSchema.array(
                                items: TrailMCPSchema.string(enum: ["platform-tools"]),
                                description: "Set up only these components. android: `platform-tools` (adb alone, no emulator or device). Not combinable with model, systemVersion, build or name."
                            ),
                        ],
                        required: ["platform"]
                    ),
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Start platform setup",
                        destructive: false,
                        idempotent: false
                    ),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let result = try await start(arguments, operations: operations)
                    return try TrailMCPResult.success(text: summary(result), output: TrailMCPResult.isoDated(result))
                }
            ),
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "cancel_platform_setup",
                    title: "Cancel platform setup",
                    description:
                        "Same as `trail setup cancel`. Stops the running setup job of `platform`, including a download another client (the Desktop, a second agent) may be watching. Read the result with get_platform_setup (`status`). Nothing happens when no job runs.",
                    inputSchema: TrailMCPSchema.rootObject(
                        properties: ["platform": platformSchema],
                        required: ["platform"]
                    ),
                    annotations: TrailMCPToolSupport.mutatingAnnotations(
                        title: "Cancel platform setup",
                        destructive: true,
                        idempotent: true
                    ),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let result = try await cancel(arguments, operations: operations)
                    return try TrailMCPResult.success(text: summary(result), output: TrailMCPResult.isoDated(result))
                }
            ),
        ]
    }

    /// Validates the arguments, then reads. Nothing reaches the client on invalid arguments.
    static func get(_ arguments: [String: Value], operations: Operations) async throws -> Answer {
        let decoded = try TrailMCPArgumentDecoder.decode(GetArguments.self, from: arguments, allowedKeys: getAllowedKeys)
        if decoded.operation != .license, decoded.id != nil {
            throw TrailMCPArgumentError(message: "id applies only to operation license.")
        }
        switch decoded.operation {
        case .status:
            let snapshot = try await operations.snapshot()
            return Answer(
                operation: "status",
                platforms: snapshot.platforms.filter { decoded.platform == nil || $0.platform == decoded.platform },
                disk: snapshot.disk
            )
        case .detect:
            let snapshot = try await operations.detect()
            return Answer(
                operation: "detect",
                platforms: snapshot.platforms.filter { decoded.platform == nil || $0.platform == decoded.platform },
                disk: snapshot.disk
            )
        case .license:
            let platform = try required(decoded.platform, operation: "license")
            guard let id = decoded.id, !id.isEmpty else {
                throw TrailMCPArgumentError(message: "Missing required argument: id (for operation license).")
            }
            let text = try await operations.license(platform, id)
            return Answer(operation: "license", message: "License \(id).", license: text)
        case .catalog:
            let platform = try required(decoded.platform, operation: "catalog")
            let snapshot = try await operations.snapshot()
            guard let entry = snapshot.platforms.first(where: { $0.platform == platform }) else {
                throw TrailClientError(
                    code: .capabilityUnavailable,
                    message: "\(platform.rawValue) setup is not available on \(TrailHostWording.thisHost)."
                )
            }
            return Answer(
                operation: "catalog",
                message: catalogText(entry),
                platforms: [entry]
            )
        }
    }

    static func cancel(_ arguments: [String: Value], operations: Operations) async throws -> Answer {
        let decoded = try TrailMCPArgumentDecoder.decode(CancelArguments.self, from: arguments, allowedKeys: cancelAllowedKeys)
        let platform = try required(decoded.platform, operation: "cancel")
        let job = try await operations.cancel(platform)
        return Answer(
            operation: "cancel",
            message: job == nil
                ? "No \(platform.rawValue) setup was running."
                : "Cancelling the \(platform.rawValue) setup. Check get_platform_setup (status) for the result.",
            job: job
        )
    }

    /// One more device of a model, a system or a name: the platform's own entry is not the plan, so
    /// the daemon decides (licenses, confirmation, blocks) and the refusals become the answer.
    private static func startAdding(_ decoded: StartArguments, platform: DevicePlatform, operations: Operations) async throws -> Answer {
        do {
            let job = try await operations.start(
                platform, decoded.confirm == true, decoded.build, decoded.model,
                decoded.acceptLicenses ?? [], decoded.systemVersion, decoded.name, decoded.components ?? []
            )
            return Answer(
                operation: "start",
                started: true,
                message: "Started. Call get_platform_setup (status) to follow the job; it keeps running without this call.",
                job: job
            )
        } catch let error as TrailClientError where error.code == .confirmationRequired {
            let summary = error.details.first { $0.key == "summary" }?.value ?? "This sets up a new device."
            return Answer(
                operation: "start",
                started: false,
                confirmationRequired: true,
                message: "Nothing started. \(summary) Ask the person; if they agree, call again with confirm: true."
            )
        } catch let error as TrailClientError where error.code == .licenseRequired {
            let ids = error.details.first { $0.key == "licenses" }?.value ?? ""
            return Answer(
                operation: "start",
                started: false,
                licenseRequired: true,
                message: "Nothing started. License(s) to accept: \(ids). Read each with get_platform_setup (license), show it to the person, then call start_platform_setup again with acceptLicenses."
            )
        }
    }

    private static func catalogText(_ entry: TrailPlatformSetupEntry) -> String {
        guard let catalog = entry.catalog else {
            return "No catalog for \(entry.platform.rawValue): \(entry.reason?.rawValue ?? entry.status.rawValue)."
        }
        let models = catalog.models.map { "\($0.name) (\($0.id))" }.joined(separator: ", ")
        let systems = catalog.systems.map { system -> String in
            var line = system.version
            if let build = system.build { line += " (\(build))" }
            if system.installed {
                line += " installed"
            } else if let reason = system.unsupportedReason {
                line += " unsupported: \(reason.rawValue)"
            } else if let bytes = system.downloadBytes {
                line += " \(gigabytes(bytes))"
            }
            return line
        }.joined(separator: ", ")
        return "Models: \(models.isEmpty ? "none" : models). Systems: \(systems.isEmpty ? "none" : systems)."
    }

    static func start(_ arguments: [String: Value], operations: Operations) async throws -> Answer {
        let decoded = try TrailMCPArgumentDecoder.decode(StartArguments.self, from: arguments, allowedKeys: startAllowedKeys)
        let platform = try required(decoded.platform, operation: "start")
        // A requested build, model, system, name or component set is not the platform's default plan: the daemon
        // plans it (licenses, confirmation, blocks) and its refusals become the answer.
        if decoded.build != nil || decoded.model != nil || decoded.systemVersion != nil || decoded.name != nil
            || !(decoded.components ?? []).isEmpty {
            return try await startAdding(decoded, platform: platform, operations: operations)
        }
        let snapshot = try await operations.snapshot()
        guard let entry = snapshot.platforms.first(where: { $0.platform == platform }) else {
            throw TrailClientError(
                code: .capabilityUnavailable,
                message: "\(platform.rawValue) setup is not available on \(TrailHostWording.thisHost)."
            )
        }
        let running = entry.job != nil && entry.job?.outcome == nil
        if !running {
            guard !entry.plan.isEmpty else {
                let state = entry.reason?.rawValue ?? entry.status.rawValue
                return Answer(
                    operation: "start",
                    started: false,
                    message: entry.status == .ready
                        ? "\(platform.rawValue) is ready; nothing to set up."
                        : "Trail has nothing to run for \(platform.rawValue) (\(state)).",
                    platforms: [entry],
                    disk: snapshot.disk
                )
            }
            let accepted = decoded.acceptLicenses ?? []
            let pending = entry.licenses.filter { !$0.accepted && !accepted.contains($0.id) }.map(\.id)
            if !pending.isEmpty {
                return Answer(
                    operation: "start",
                    started: false,
                    licenseRequired: true,
                    message: "Nothing started. License(s) to accept: \(pending.joined(separator: ", ")). Read each with get_platform_setup (license), show it to the person, then call start_platform_setup again with acceptLicenses.",
                    platforms: [entry],
                    disk: snapshot.disk
                )
            }
            guard decoded.confirm == true else {
                let download = entry.plan.compactMap(\.downloadBytes).reduce(0, +)
                let peak = entry.plan.compactMap(\.peakDiskBytes).max()
                var message = "Nothing started. This sets up \(platform.rawValue)"
                if download > 0 { message += " and downloads about \(gigabytes(download))" }
                if let peak { message += ", needing up to \(gigabytes(peak)) free (\(gigabytes(snapshot.disk.freeBytes)) free now)" }
                message += ". Ask the person; if they agree, call again with confirm: true."
                return Answer(
                    operation: "start",
                    started: false,
                    confirmationRequired: true,
                    message: message,
                    platforms: [entry],
                    disk: snapshot.disk
                )
            }
        }
        let job = try await operations.start(
            platform, decoded.confirm == true, decoded.build, decoded.model, decoded.acceptLicenses ?? [],
            decoded.systemVersion, decoded.name, decoded.components ?? []
        )
        return Answer(
            operation: "start",
            started: true,
            message: "Started. Call get_platform_setup (status) to follow the job; it keeps running without this call.",
            job: job
        )
    }

    private static func required(_ platform: DevicePlatform?, operation: String) throws -> DevicePlatform {
        guard let platform else {
            throw TrailMCPArgumentError(message: "Missing required argument: platform (for \(operation)).")
        }
        return platform
    }

    private static func gigabytes(_ bytes: Int64) -> String {
        let value = Double(bytes) / 1_000_000_000
        let text = value >= 10 ? String(Int(value.rounded())) : String(format: "%.1f", value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) + " GB" : text + " GB"
    }

    static func summary(_ result: Answer) -> String {
        if let message = result.message { return message }
        let platforms = (result.platforms ?? []).map { entry -> String in
            let running = entry.job.flatMap { $0.outcome == nil ? $0.phase.rawValue : nil }
            return "\(entry.platform.rawValue) \(running ?? entry.reason?.rawValue ?? entry.status.rawValue)"
        }
        return platforms.isEmpty ? "No platforms." : platforms.joined(separator: "; ") + "."
    }

    // MARK: Output schemas (closed; the keys are the Codable keys of the TrailClient models)

    private static func strings<Enum: CaseIterable & RawRepresentable>(_ type: Enum.Type) -> Value where Enum.RawValue == String {
        TrailMCPSchema.string(enum: type.allCases.map(\.rawValue))
    }

    private static let bytes = TrailMCPSchema.integer(minimum: 0)
    private static let reasonSchema = strings(TrailPlatformSetupReason.self)
    private static let platformValue = TrailMCPSchema.string(enum: DevicePlatform.allCases.map(\.rawValue))

    /// The synthesized Codable of an enum case without payload: `{"succeeded": {}}`.
    private static func caseObject(_ name: String, _ properties: [String: Value] = [:], required: [String] = []) -> Value {
        TrailMCPSchema.object(
            properties: [name: TrailMCPSchema.object(properties: properties, required: required)],
            required: [name]
        )
    }

    static let jobSchema = TrailMCPSchema.object(
        properties: [
            "id": TrailMCPSchema.string(),
            "platform": platformValue,
            "steps": TrailMCPSchema.array(items: strings(TrailPlatformSetupStepKind.self)),
            "phase": strings(TrailPlatformSetupPhase.self),
            "outcome": TrailMCPSchema.oneOf([
                caseObject("succeeded"),
                caseObject("cancelled"),
                caseObject("interrupted"),
                caseObject(
                    "failed", ["_0": strings(TrailPlatformSetupFailureClass.self)], required: ["_0"]
                ),
            ]),
            "bytesDone": bytes,
            "bytesTotal": bytes,
            "bytesPerSecond": TrailMCPSchema.number(minimum: 0),
            "consecutiveFailures": TrailMCPSchema.integer(minimum: 0),
            "startedAt": TrailMCPSchema.string(description: "ISO 8601."),
            "updatedAt": TrailMCPSchema.string(description: "ISO 8601."),
            "stepIndex": TrailMCPSchema.integer(minimum: 0),
            "resumable": TrailMCPSchema.boolean(),
            "bytesResumedFrom": bytes,
        ],
        required: ["id", "platform", "steps", "phase", "consecutiveFailures", "startedAt", "updatedAt", "resumable"]
    )

    static let diskSchema = TrailMCPSchema.object(
        properties: ["freeBytes": bytes, "volume": TrailMCPSchema.string()],
        required: ["freeBytes", "volume"]
    )

    static let licenseTextSchema = TrailMCPSchema.object(
        properties: ["id": TrailMCPSchema.string(), "text": TrailMCPSchema.string()],
        required: ["id", "text"]
    )

    /// One platform's entry, also what `run_doctor` reports under `setup.platforms`.
    static let entrySchema = TrailMCPSchema.object(
        properties: [
            "platform": platformValue,
            "status": strings(TrailPlatformSetupStatus.self),
            "reason": reasonSchema,
            "toolchain": TrailMCPSchema.object(
                properties: [
                    "name": TrailMCPSchema.string(),
                    "version": TrailMCPSchema.string(),
                    "path": TrailMCPSchema.string(),
                    "minimumVersion": TrailMCPSchema.string(),
                ],
                required: ["name", "version"]
            ),
            "system": TrailMCPSchema.object(
                properties: [
                    "name": TrailMCPSchema.string(),
                    "version": TrailMCPSchema.string(),
                    "build": TrailMCPSchema.string(),
                    "installed": TrailMCPSchema.boolean(),
                ],
                required: ["name", "version", "installed"]
            ),
            "device": TrailMCPSchema.object(
                properties: [
                    "name": TrailMCPSchema.string(),
                    "modelID": TrailMCPSchema.string(),
                    "exists": TrailMCPSchema.boolean(),
                ],
                required: ["name", "exists"]
            ),
            "plan": TrailMCPSchema.array(
                items: TrailMCPSchema.object(
                    properties: [
                        "kind": strings(TrailPlatformSetupStepKind.self),
                        "downloadBytes": bytes,
                        "peakDiskBytes": bytes,
                        "blockedBy": TrailMCPSchema.oneOf([
                            caseObject(
                                "insufficientDisk", ["needBytes": bytes, "freeBytes": bytes],
                                required: ["needBytes", "freeBytes"]
                            ),
                            caseObject("toolchain", ["reason": reasonSchema], required: ["reason"]),
                            caseObject("deviceInUse", ["deviceID": TrailMCPSchema.string()], required: ["deviceID"]),
                        ]),
                        "component": TrailMCPSchema.string(),
                    ],
                    required: ["kind"]
                )
            ),
            "job": jobSchema,
            "licenses": TrailMCPSchema.array(
                items: TrailMCPSchema.object(
                    properties: ["id": TrailMCPSchema.string(), "accepted": TrailMCPSchema.boolean()],
                    required: ["id", "accepted"]
                )
            ),
            "catalog": TrailMCPSchema.object(
                properties: [
                    "models": TrailMCPSchema.array(
                        items: TrailMCPSchema.object(
                            properties: ["id": TrailMCPSchema.string(), "name": TrailMCPSchema.string()],
                            required: ["id", "name"]
                        )
                    ),
                    "systems": TrailMCPSchema.array(
                        items: TrailMCPSchema.object(
                            properties: [
                                "version": TrailMCPSchema.string(),
                                "build": TrailMCPSchema.string(),
                                "installed": TrailMCPSchema.boolean(),
                                "downloadBytes": bytes,
                                "unsupportedReason": reasonSchema,
                            ],
                            required: ["version", "installed"]
                        )
                    ),
                ],
                required: ["models", "systems"]
            ),
            "components": TrailMCPSchema.array(
                items: TrailMCPSchema.object(
                    properties: [
                        "id": TrailMCPSchema.string(),
                        "installed": TrailMCPSchema.boolean(),
                        "version": TrailMCPSchema.string(),
                        "path": TrailMCPSchema.string(),
                    ],
                    required: ["id", "installed"]
                )
            ),
        ],
        required: ["platform", "status", "plan", "licenses", "components"]
    )

    /// `TrailPlatformSetupSnapshot`: what `run_doctor` reports under `setup`.
    static let snapshotSchema = TrailMCPSchema.object(
        properties: ["platforms": TrailMCPSchema.array(items: entrySchema), "disk": diskSchema],
        required: ["platforms", "disk"]
    )

    private static let outputSchema = TrailMCPSchema.rootObject(
        properties: [
            "operation": TrailMCPSchema.string(enum: ["status", "catalog", "license", "detect", "start", "cancel"]),
            "started": TrailMCPSchema.boolean(),
            "confirmationRequired": TrailMCPSchema.boolean(),
            "licenseRequired": TrailMCPSchema.boolean(),
            "license": licenseTextSchema,
            "message": TrailMCPSchema.string(),
            "platforms": TrailMCPSchema.array(items: entrySchema),
            "disk": diskSchema,
            "job": jobSchema,
        ],
        required: ["operation"]
    )
}
