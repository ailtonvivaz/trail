import ArgumentParser
import TrailHost
import Foundation
import TrailClient
import TrailInstallation

/// What `trail update` needs from the outside: the feed and the hand-off to the app. Tests inject fakes.
struct TrailCommandUpdateEnvironment: Sendable {
    var installedVersion: @Sendable () -> TrailProductVersion
    /// The newest release of the feed against the installed version; `variables` carry `TRAIL_UPDATE_FEED_URL`.
    var check: @Sendable (_ variables: [String: String]) async throws -> TrailUpdateStatus
    /// Asks the app at the URL to install the newest release (`trail://update?install=1&token=...`);
    /// `variables` pick the data folder that holds the one-time token.
    var requestInstall: @Sendable (_ application: URL, _ variables: [String: String]) throws -> Void

    static let live = Self(
        installedVersion: { TrailProductVersion.current },
        check: { variables in
            try await TrailUpdateFeed.check(installed: .current, environment: variables)
        },
        requestInstall: { application, variables in
            let token = try TrailUpdateRequestToken.live(environment: variables).issue()
            try TrailDesktopLink.open(TrailDesktopLink.updateInstall(token: token), application: application)
        }
    )
}

/// `trail update`: says whether a newer Trail exists and, with `--confirm`, has the app install it.
struct UpdateCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "update",
        abstract: "Check for a newer Trail and, with --confirm, update this installation.",
        discussion: """
            With no option, prints the installed version, the latest release, how this Trail was \
            installed and what to do; it changes nothing. --confirm updates an app installation: \
            Trail Desktop installs the release and relaunches itself. A Homebrew or standalone \
            installation only prints its own update instruction; Trail never runs it for you.
            """
    )

    @Flag(name: .long, help: "Update this Trail when it is an app installation and a newer release exists.")
    var confirm = false

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let json = json
        let confirm = confirm
        try await runCommand(command: "update", json: json) { environment, output in
            let report = try await updateReport(environment: environment, confirm: confirm)
            try output.success(command: "update", payload: report, json: json, human: report.humanLines.joined(separator: "\n"))
        }
    }
}

struct TrailUpdateReport: Encodable, Equatable {
    enum Action: String, Encodable {
        /// Up to date, or nothing was asked.
        case none
        /// The app was asked to install; it relaunches when done.
        case requested
        /// This channel updates by its own instruction (`instruction`).
        case manual
    }

    let installed: String
    let latest: String
    let updateAvailable: Bool
    /// A newer release exists but needs a newer macOS than this Mac runs.
    let requiresNewerSystem: Bool
    let minimumSystemVersion: String?
    let channel: String
    let action: Action
    let downloadURL: String
    let instruction: String?
    let message: String

    var humanLines: [String] {
        var lines = [
            "Installed: \(installed)",
            "Latest:    \(latest)",
            "Channel:   \(channel)",
            message,
        ]
        if let instruction, action != .requested { lines.append(instruction) }
        return lines
    }
}

func updateReport(environment: TrailCommandEnvironment, confirm: Bool) async throws -> TrailUpdateReport {
    let status: TrailUpdateStatus
    do {
        status = try await environment.update.check(environment.variables)
    } catch let error as TrailUpdateFeedError {
        throw updateFeedError(error)
    }
    let executable = environment.commandLink.executable
    let channel = TrailInstallationChannel.detect(executable: executable)
    let instruction = channel.updateInstruction(executable: executable)

    func report(_ action: TrailUpdateReport.Action, _ message: String, instruction: String? = nil) -> TrailUpdateReport {
        TrailUpdateReport(
            installed: status.installed.description,
            latest: status.latest.description,
            updateAvailable: status.isUpdateAvailable,
            requiresNewerSystem: status.requiresNewerSystem,
            minimumSystemVersion: status.minimumSystemVersion,
            channel: channel.rawValue,
            action: action,
            downloadURL: status.downloadURL.absoluteString,
            instruction: instruction,
            message: message
        )
    }

    if status.requiresNewerSystem {
        let system = status.minimumSystemVersion.map { "macOS \($0)" } ?? "a newer macOS"
        return report(.none, "Trail \(status.latest) needs \(system); \(TrailHostWording.thisHost) cannot install it.")
    }
    guard status.isUpdateAvailable else {
        return report(.none, "Trail is up to date.")
    }
    switch channel {
    case .app:
        guard confirm else {
            return report(.none, "Trail \(status.latest) is available. Run `trail update --confirm` to install it.")
        }
        guard let bundle = TrailInstallationChannel.appBundle(executable: executable) else {
            throw TrailClientError(
                code: .capabilityUnavailable,
                message: "The Trail app that holds this command could not be located.",
                details: [TrailErrorDetail(key: "remediation", value: instruction)]
            )
        }
        try environment.update.requestInstall(bundle, environment.variables)
        return report(.requested, "Asked Trail to install \(status.latest). It relaunches when the update is ready.")
    case .homebrew, .standalone:
        // Never executes: a package manager or a download is the person's to run.
        return report(.manual, "Trail \(status.latest) is available. Update with:", instruction: instruction)
    }
}

private func updateFeedError(_ error: TrailUpdateFeedError) -> TrailClientError {
    switch error {
    case .invalidFeedURL:
        TrailClientError(code: .invalidArgument, message: error.description)
    case .network, .httpStatus:
        TrailClientError(
            code: .capabilityUnavailable,
            message: error.description,
            retryable: true,
            details: [TrailErrorDetail(key: "remediation", value: "Check the connection and run `trail update` again.")]
        )
    case .malformedFeed, .noItems:
        TrailClientError(code: .internal, message: error.description)
    }
}
