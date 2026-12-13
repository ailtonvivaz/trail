import ArgumentParser
import Foundation
import TrailClient
import TrailInstallation

struct DoctorCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Check whether this Mac can run Trail's iOS and Android platforms.",
        discussion: """
            Read-only: runs the daemon's bounded readiness probes (starting the daemon when none \
            is running) and never boots a device. One ready platform is enough. Exits non-zero \
            when no platform can run Trail.
            """
    )

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    @Option(
        name: .long,
        help: "Fix a problem the doctor reported before checking again. The only fix is adb-server: restart the adb server."
    )
    var fix: DoctorFix?

    @OptionGroup var confirmation: TrailConfirmationOptions

    mutating func validate() throws {
        if confirmation.confirm, fix == nil {
            throw ValidationError("--confirm goes with --fix.")
        }
    }

    mutating func run() async throws {
        let json = json
        let fix = fix
        let confirmed = confirmation.confirm
        var canUseTrail = true
        try await runCommand(command: "doctor", json: json) { environment, output in
            if let fix {
                try await apply(fix, confirmed: confirmed, environment: environment, json: json)
            }
            let report = try await environment.hostReadiness()
            canUseTrail = report.canUseTrail
            // The setup state is the platform setup detection `trail setup` prints, not a second
            // set of checks; a failed read is stated, never dropped.
            var setup: TrailPlatformSetupSnapshot?
            var setupFailure: TrailPlatformSetupUnavailable?
            do {
                setup = try await environment.platformSetup()
            } catch {
                setupFailure = TrailPlatformSetupUnavailable(error: error)
            }
            try output.success(
                command: "doctor",
                payload: DoctorPayload(report: report, setup: setup, setupUnavailable: setupFailure),
                json: json,
                human: (
                    doctorLines(report) + doctorSetupLines(setup, failure: setupFailure)
                        + legacyDataHomeLines(variables: environment.variables)
                ).joined(separator: "\n")
            )
        }
        // The report is already printed; the exit code carries the verdict.
        if !canUseTrail { throw ExitCode.failure }
    }
}

/// The readiness report with the platform setup state beside it (`setup`, the `platformSetup` topic's
/// document); every readiness field keeps its place.
struct DoctorPayload: Encodable {
    let report: HostReadinessReport
    let setup: TrailPlatformSetupSnapshot?
    /// Why `setup` is missing, when the setup state could not be read.
    let setupUnavailable: TrailPlatformSetupUnavailable?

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

/// What `trail doctor --fix` can repair.
enum DoctorFix: String, CaseIterable, ExpressibleByArgument {
    case adbServer = "adb-server"
}

/// Applies a fix with the person's `--confirm`. Without it nothing runs and the command stops
/// with the warning (the same `confirmation_required` shape the daemon's own refusals print).
private func apply(
    _ fix: DoctorFix,
    confirmed: Bool,
    environment: TrailCommandEnvironment,
    json: Bool
) async throws {
    switch fix {
    case .adbServer:
        guard confirmed else {
            throw TrailClientError(
                code: .confirmationRequired,
                message: "Restarting the adb server needs your confirmation.",
                details: [
                    .init(key: "effect", value: "adb.server.restart"),
                    .init(key: "summary", value: ADBServerRestartNotice.warning),
                ]
            )
        }
        try await withTrailProgress(
            environment: environment,
            json: json,
            stage: "Restarting the adb server…"
        ) {
            // The person's `--confirm` is the confirmation the daemon asks for as well.
            try await TrailCallConfirmation.$isConfirmed.withValue(true) {
                try await environment.pairing.restartADBServer()
            }
        }
    }
}

/// The platform lines `trail daemon status` also prints, then the one answer the person came for.
func doctorLines(_ report: HostReadinessReport) -> [String] {
    let ready = report.probes.filter { $0.status == .ready }.map { hostPlatformName($0.platform, environment: $0.environment) }
    let verdict = report.canUseTrail
        ? "Ready: \(ready.joined(separator: " + "))"
        : "Not ready: no platform can run Trail on this Mac."
    return hostPlatformLines(report) + pollExceptionLines(report.pollExceptions) + ["", verdict]
}

/// What each platform still needs to have a device (the Simulator runtime for the Xcode in use and
/// its size, a simulator; the Android tools, system image and AVD), as `trail setup` words it.
func doctorSetupLines(_ setup: TrailPlatformSetupSnapshot?, failure: TrailPlatformSetupUnavailable?) -> [String] {
    guard let setup else {
        return ["", "Setup: could not read the setup state (\((failure?.message ?? "unknown error").trimmingCharacters(in: CharacterSet(charactersIn: "."))))."]
    }
    return ["", "Setup:"] + SetupText.lines(for: setup).map { "  " + $0 }
}

/// The observations that still read on a timer: informational, never a verdict.
func pollExceptionLines(_ exceptions: [ObservationPollException]) -> [String] {
    guard !exceptions.isEmpty else { return [] }
    return ["", "Read on a timer (the platform has no event):"] + exceptions.map { exception in
        let platforms = exception.platforms.map { hostPlatformName($0) }.joined(separator: " + ")
        let interval = exception.intervalMilliseconds % 1_000 == 0
            ? "\(exception.intervalMilliseconds / 1_000) s"
            : "\(exception.intervalMilliseconds) ms"
        return "  \(exception.code): \(exception.topics.joined(separator: ", ")) every \(interval) on \(platforms). \(exception.reason)"
    }
}

/// The warning for a data folder that is the old Node Trail's `~/.trail` (a leftover `TRAIL_HOME`).
/// Only the resolved path is compared, never the folder's content.
func legacyDataHomeLines(
    variables: [String: String],
    homeDirectory: URL = TrailUserHome.directory
) -> [String] {
    let dataHome = TrailDataHome.resolve(
        environment: variables,
        homeDirectory: homeDirectory,
        daemonExecutable: TrailDaemonExecutable.resolve(configured: nil)
    )
    let legacy = homeDirectory.appendingPathComponent(".trail", isDirectory: true).standardizedFileURL
    guard dataHome.standardizedFileURL.path == legacy.path else { return [] }
    return [
        "",
        "Warning: the data folder is \(dataHome.path), the old Trail's folder. "
            + "Remove \(TrailProduct.homeEnvironmentKey) from the environment.",
    ]
}
