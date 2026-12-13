import Foundation
import MCP
import TrailClient

/// Doctor over MCP: the daemon's canonical readiness report, exactly what `trail doctor` prints.
/// The verdict is the report's own `canUseTrail` (one usable platform is enough), never a second
/// rule here. Read-only; it never starts a device.
enum DoctorTool {
    private struct EmptyArguments: Decodable, Sendable {}

    static func definitions(client: any TrailMCPClient) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "run_doctor",
                    title: "Check this Mac for Trail",
                    description:
                        "Read-only environment check, same result as `trail doctor`: whether Xcode (iOS) and the Android SDK (Android) can run Trail on this Mac, how many devices each has, which toolchain was resolved, and the reason and setup step when a platform cannot run. `canUseTrail` is true when at least one platform is ready. When a check says the adb server was started by another program (fix adb-server, the CLI's `trail doctor --fix adb-server`), restart_adb_server restarts it; that needs the user's yes.",
                    inputSchema: TrailMCPSchema.rootObject(),
                    annotations: TrailMCPToolSupport.readOnlyAnnotations(
                        title: "Check this Mac for Trail"
                    ),
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    _ = try TrailMCPArgumentDecoder.decode(
                        EmptyArguments.self,
                        from: arguments,
                        allowedKeys: []
                    )
                    let report = try await client.hostReadiness()
                    // The same platform setup detection `get_platform_setup` (status) reads; a failed read is
                    // stated in the text, never dropped.
                    var setup: TrailPlatformSetupSnapshot?
                    var setupFailure: TrailPlatformSetupUnavailable?
                    do {
                        setup = try await client.platformSetup()
                    } catch {
                        setupFailure = TrailPlatformSetupUnavailable(error: error)
                    }
                    return try TrailMCPResult.success(
                        text: summary(report) + setupSummary(setup, failure: setupFailure),
                        output: DoctorPayload(report: report, setup: setup, setupUnavailable: setupFailure)
                    )
                }
            )
        ]
    }

    /// The readiness report with the platform setup state beside it, or why that state is unavailable.
    struct DoctorPayload: Codable, Sendable {
        let report: HostReadinessReport
        let setup: TrailPlatformSetupSnapshot?
        let setupUnavailable: TrailPlatformSetupUnavailable?

        init(
            report: HostReadinessReport,
            setup: TrailPlatformSetupSnapshot?,
            setupUnavailable: TrailPlatformSetupUnavailable? = nil
        ) {
            self.report = report
            self.setup = setup
            self.setupUnavailable = setupUnavailable
        }

        init(from decoder: any Decoder) throws {
            report = try HostReadinessReport(from: decoder)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            setup = try container.decodeIfPresent(TrailPlatformSetupSnapshot.self, forKey: .setup)
            setupUnavailable = try container.decodeIfPresent(
                TrailPlatformSetupUnavailable.self, forKey: .setupUnavailable)
        }

        private enum CodingKeys: String, CodingKey {
            case setup
            case setupUnavailable
        }

        func encode(to encoder: any Encoder) throws {
            try report.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(setup, forKey: .setup)
            try container.encodeIfPresent(setupUnavailable, forKey: .setupUnavailable)
        }
    }

    static func setupSummary(_ setup: TrailPlatformSetupSnapshot?, failure: TrailPlatformSetupUnavailable?) -> String {
        guard let setup else {
            let cause = (failure?.message ?? "unknown error").trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return " Setup state unavailable: \(cause)."
        }
        let platforms = setup.platforms.map { entry in
            "\(entry.platform.rawValue) \(entry.reason?.rawValue ?? entry.status.rawValue)"
        }
        return platforms.isEmpty ? "" : " Setup: \(platforms.joined(separator: ", ")); get_platform_setup has the plan."
    }

    static func summary(_ report: HostReadinessReport) -> String {
        let verdict = report.canUseTrail
            ? "Trail can run on this Mac"
            : "Trail cannot run on this Mac"
        let platforms = report.probes.map { probe in
            let name = probe.environment == .physical
                ? "\(probe.platform.rawValue) device"
                : probe.platform.rawValue
            var line = "\(name) \(probe.status.rawValue)"
            if probe.status == .ready {
                let count = probe.availableDeviceCount
                line += " (\(count) \(count == 1 ? "device" : "devices"))"
            } else if let diagnostic = probe.diagnostic {
                line += " [\(diagnostic.code)]"
            }
            let checks = probe.hostChecks + probe.physicalDevices.flatMap(\.checks)
            let needAttention = checks.filter { $0.status != .passed }.count
            if needAttention > 0 {
                line += ", \(needAttention) check(s) need attention"
            }
            return line
        }
        let platformText = platforms.isEmpty ? "no platform adapters" : platforms.joined(separator: ", ")
        let withoutShell = report.probes.flatMap(\.shellFrameAdvisories)
        var text = "\(verdict); platforms: \(platformText)."
        if !withoutShell.isEmpty {
            let repairable = withoutShell.filter { $0.repair != nil }.count
            text += " \(withoutShell.count) device(s) whose configuration lacks its frame (\(repairable) shown by Trail anyway; repair_device_frame repairs the Emulator's window)."
        }
        if !report.pollExceptions.isEmpty {
            text += " Read on a timer (no platform event): \(report.pollExceptions.map(\.code).joined(separator: ", ")); see pollExceptions."
        }
        return text
    }

    private static let outputSchema = TrailMCPSchema.rootObject(
        properties: DaemonTool.hostReadinessProperties.merging([
            "setup": SetupTool.snapshotSchema,
            "setupUnavailable": TrailMCPSchema.object(
                properties: ["code": TrailMCPSchema.string(), "message": TrailMCPSchema.string()],
                required: ["code", "message"]
            ),
        ]) { first, _ in first },
        required: DaemonTool.hostReadinessRequired
    )
}
