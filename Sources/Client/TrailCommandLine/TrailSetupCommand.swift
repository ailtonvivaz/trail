import ArgumentParser
import Foundation
import TrailClient

/// `trail setup`: what each platform needs before it has a device (iOS: the Simulator runtime and a
/// simulator) and the daemon-owned job that gets it there. The same document and the same rules as
/// the Desktop's platform row and the MCP's `get_platform_setup`, `start_platform_setup` and `cancel_platform_setup` tools.
struct SetupCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "setup",
        abstract: "See what each platform needs and set it up: download the iOS Simulator runtime and create a simulator.",
        discussion: """
            With no subcommand, prints one line per platform. `start` runs the platform's plan as a \
            job owned by the Trail daemon: it keeps going if this command stops, if you close the \
            Desktop or press ⌘Q; only quitting Trail completely stops it. Starting downloads gigabytes, \
            so it needs --confirm; without it the command prints what it would do and stops. Starting \
            while a job runs for that platform joins the job. Trail never installs or updates Xcode.
            """,
        subcommands: [
            SetupStatusCommand.self,
            SetupStartCommand.self,
            SetupCancelCommand.self,
            SetupLicenseCommand.self,
            SetupCatalogCommand.self,
            SetupWatchCommand.self,
            SetupDetectCommand.self,
        ],
        defaultSubcommand: SetupStatusCommand.self
    )
}

enum SetupPlatformArgument: String, ExpressibleByArgument, CaseIterable {
    case ios
    case android

    var platform: DevicePlatform {
        switch self {
        case .ios: .ios
        case .android: .android
        }
    }
}

struct SetupStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Print what each platform needs, the plan size and the free disk space."
    )

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let json = json
        try await runCommand(command: "setup.status", json: json) { environment, output in
            let snapshot = try await environment.platformSetup()
            try output.success(
                command: "setup.status",
                payload: snapshot,
                json: json,
                human: SetupText.lines(for: snapshot).joined(separator: "\n")
            )
        }
    }
}

struct SetupDetectCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "detect",
        abstract: "Check every platform again now (after installing Xcode, for example)."
    )

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let json = json
        try await runCommand(command: "setup.detect", json: json) { environment, output in
            let snapshot = try await environment.detectPlatformSetup()
            try output.success(
                command: "setup.detect",
                payload: snapshot,
                json: json,
                human: SetupText.lines(for: snapshot).joined(separator: "\n")
            )
        }
    }
}

struct SetupCancelCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cancel",
        abstract: "Cancel the platform's running setup job."
    )

    @Argument(help: "ios|android")
    var platform: SetupPlatformArgument

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let platform = platform.platform
        let json = json
        try await runCommand(command: "setup.cancel", json: json) { environment, output in
            let job = try await environment.cancelPlatformSetup(platform)
            let name = SetupText.platformName(platform)
            try output.success(
                command: "setup.cancel",
                payload: SetupCancelResult(platform: platform, job: job),
                json: json,
                human: job == nil ? "No \(name) setup was running." : "Cancelling the \(name) setup."
            )
        }
    }
}

struct SetupLicenseCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "license",
        abstract: "Print the text of a license a platform's setup needs accepted (see `trail setup`)."
    )

    @Argument(help: "ios|android")
    var platform: SetupPlatformArgument

    @Argument(help: "The license id `trail setup` lists.")
    var id: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let platform = platform.platform
        let id = id
        let json = json
        try await runCommand(command: "setup.license", json: json) { environment, output in
            let license = try await environment.platformSetupLicense(platform, id)
            try output.success(command: "setup.license", payload: license, json: json, human: license.text)
        }
    }
}

struct SetupCatalogCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "catalog",
        abstract: "List the models and systems a new device can be made from (installed, download size, what is unavailable).",
        discussion: """
            The ids it prints are what `trail setup start <platform> --model` takes; systems are picked \
            with --build (iOS runtime build) or --api (Android API level). Starting with --model, \
            --build/--api or --name adds one more device, even when the platform is ready. A system \
            lists the models it runs (`modelIds` in --json); pick the system first, then one of its models.
            """
    )

    @Argument(help: "ios|android")
    var platform: SetupPlatformArgument

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let platform = platform.platform
        let json = json
        try await runCommand(command: "setup.catalog", json: json) { environment, output in
            let snapshot = try await environment.platformSetup()
            guard let entry = snapshot.platforms.first(where: { $0.platform == platform }) else {
                throw TrailClientError(
                    code: .capabilityUnavailable,
                    message: "\(SetupText.platformName(platform)) setup is not available on this Mac."
                )
            }
            try output.success(
                command: "setup.catalog",
                payload: SetupCatalogResult(platform: platform, catalog: entry.catalog),
                json: json,
                human: SetupText.catalogLines(for: entry).joined(separator: "\n")
            )
        }
    }
}

struct SetupCatalogResult: Encodable {
    let platform: DevicePlatform
    /// Nil while the platform's toolchain is missing.
    let catalog: TrailPlatformSetupCatalog?
}

struct SetupCancelResult: Encodable {
    let platform: DevicePlatform
    /// The job after the cancel was asked; nil when none ran.
    let job: TrailPlatformSetupJob?
}

struct SetupWatchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "watch",
        abstract: "Follow the setup state of every platform until interrupted: the platformSetup topic, as trail observe."
    )

    @Flag(name: .long, help: "Print the current state once and exit.")
    var once = false

    @Flag(name: .long, help: "Emit one NDJSON object per message.")
    var json = false

    mutating func run() async throws {
        let once = once
        let json = json
        try await runCommand(command: "setup.watch", json: json) { environment, _ in
            try await runObserve(
                stream: environment.observe.platformSetup(),
                once: once,
                json: json,
                environment: environment,
                encode: observeEncode,
                describe: { SetupText.observeLine($0, prefix: observePrefix("platformSetup", $1)) }
            )
        }
    }
}

struct SetupStartCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "start",
        abstract: "Run the platform's setup plan (iOS: download the Simulator runtime, create a simulator).",
        discussion: """
            Needs --confirm: the plan downloads gigabytes. Without it the command prints the steps, \
            the download size and the disk space it needs, and exits non-zero. Without --detach it \
            follows the job until it ends and exits 0 only when it succeeded; Ctrl-C detaches, the \
            job keeps running in the daemon (`trail setup cancel ios` stops it). --model picks the \
            simulator's device type (a CoreSimulator device type ID); the default is the newest \
            iPhone Pro the runtime supports. --build picks another runtime build. --model, --build or \
            --api (the system, see `trail setup catalog`) and --name add one more device of that \
            combination, even when the platform is ready; the system downloads first when it is not \
            installed.
            """
    )

    @Argument(help: "ios|android")
    var platform: SetupPlatformArgument

    @Option(name: .long, help: "Runtime build to install (default: the one matching the selected Xcode).")
    var build: String?

    @Option(name: .long, help: "Device type ID of the simulator to create (default: the newest iPhone Pro).")
    var model: String?

    @Option(name: .long, help: "License id to accept (repeatable); read it first with `trail setup license <platform> <id>`.")
    var acceptLicense: [String] = []

    @Option(
        name: [.long, .customLong("api")],
        help: "System to set up: an Android API level (--api 36) or an iOS version from `trail setup catalog` (default: the platform's choice)."
    )
    var systemVersion: String?

    @Option(name: .long, help: "Name of the device to create (default: the model's name).")
    var name: String?

    @Option(
        name: .long,
        help: "Set up only this component (repeatable): `platform-tools` installs Android's adb without the emulator, system image or device."
    )
    var component: [String] = []

    @Flag(name: .long, help: "Return as soon as the job started instead of following it.")
    var detach = false

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    @OptionGroup var confirmation: TrailConfirmationOptions

    mutating func run() async throws {
        let platform = platform.platform
        let build = build
        let model = model
        let acceptedLicenses = acceptLicense
        let systemVersion = systemVersion
        let deviceName = name
        let components = component
        let detach = detach
        let json = json
        let confirmed = confirmation.confirm
        try await runCommand(command: "setup.start", json: json) { environment, output in
            let name = SetupText.platformName(platform)
            // The daemon decides (ready, blocked, licenses, confirmation): one rule for the CLI,
            // the MCP and the Desktop. The CLI only adds how to answer a license refusal.
            let job: TrailPlatformSetupJob
            do {
                job = try await environment.startPlatformSetup(
                    platform, confirmed, build, model, acceptedLicenses, systemVersion, deviceName, components
                )
            } catch let error as TrailClientError where error.code == .licenseRequired {
                let ids = error.details.first { $0.key == "licenses" }?.value ?? ""
                throw TrailClientError(
                    code: .licenseRequired,
                    message: "\(name) setup needs these licenses accepted: \(ids). "
                        + "Read each with `trail setup license \(platform.rawValue) <id>`, then pass `--accept-license <id>`.",
                    details: error.details
                )
            }
            if detach {
                try output.success(
                    command: "setup.start",
                    payload: SetupStartResult(platform: platform, started: true, job: job),
                    json: json,
                    human: "Started the \(name) setup (job \(job.id)). It keeps running in the daemon; "
                        + "follow it with `trail setup watch`, stop it with `trail setup cancel \(platform.rawValue)`."
                )
                return
            }
            try await Self.follow(job: job, platform: platform, environment: environment, output: output, json: json)
        }
    }

    /// Shows the job's progress by the `platformSetup` topic (no polling) until it ends. Ctrl-C
    /// detaches: the job belongs to the daemon and goes on.
    private static func follow(
        job: TrailPlatformSetupJob,
        platform: DevicePlatform,
        environment: TrailCommandEnvironment,
        output: TrailCommandOutput,
        json: Bool
    ) async throws {
        let name = SetupText.platformName(platform)
        if !json {
            environment.writeStandardError("Setting up \(name) (job \(job.id)). Ctrl-C leaves it running.\n")
        }
        let progress = environment.progress(json: json)
        await progress.start(stage: SetupText.progress(of: job))
        let result: SetupFollowResult
        do {
            result = try await followSetupJob(
                jobID: job.id,
                platform: platform,
                stream: environment.observe.platformSetup(),
                waitForInterrupt: environment.waitForInterrupt,
                onProgress: { await progress.update(stage: $0) }
            )
            await progress.finish()
        } catch {
            await progress.finish()
            throw error
        }
        switch result {
        case let .finished(finished):
            guard case .succeeded? = finished.outcome else {
                throw setupFailure(finished, platform: platform)
            }
            try output.success(
                command: "setup.start",
                payload: SetupStartResult(platform: platform, started: true, job: finished),
                json: json,
                human: SetupText.finished(finished, platform: platform)
            )
        case .detached:
            try output.success(
                command: "setup.start",
                payload: SetupStartResult(platform: platform, started: true, job: job),
                json: json,
                human: "Stopped watching. The \(name) setup keeps running in the daemon; "
                    + "follow it with `trail setup watch`, stop it with `trail setup cancel \(platform.rawValue)`."
            )
        case .clearedReady:
            try output.success(
                command: "setup.start",
                payload: SetupStartResult(platform: platform, started: true, job: job),
                json: json,
                human: "\(name) is ready."
            )
        case .lost:
            throw TrailClientError(
                code: .internal,
                message: "The \(name) setup job is no longer reported. Run `trail setup` to see where it stands."
            )
        }
    }
}

struct SetupStartResult: Encodable {
    let platform: DevicePlatform
    /// False when the platform was already ready and nothing ran.
    let started: Bool
    let job: TrailPlatformSetupJob?
}

/// The error a finished, unsuccessful job exits with: the failure phrase, retryable when trying
/// again can help.
func setupFailure(_ job: TrailPlatformSetupJob, platform: DevicePlatform) -> TrailClientError {
    let message = SetupText.finished(job, platform: platform)
    switch job.outcome {
    case .cancelled?:
        return TrailClientError(code: .cancelled, message: message)
    case let .failed(failure)?:
        return TrailClientError(
            code: failure == .timeout ? .timeout : .internal,
            message: message,
            retryable: true
        )
    default:
        return TrailClientError(code: .internal, message: message, retryable: true)
    }
}

enum SetupFollowResult: Sendable, Equatable {
    case finished(TrailPlatformSetupJob)
    /// The person interrupted; the job goes on.
    case detached
    /// The daemon cleared the finished job once detection read the platform ready: success.
    case clearedReady
    /// The snapshot no longer carries the job and the platform is not ready.
    case lost
}

/// Reads the `platformSetup` observation until the job `jobID` ends, reporting each state as the
/// text the progress line shows. Returns `.detached` on interrupt. The first snapshot arrives on
/// subscribe, so a job that ended before the subscription still resolves.
func followSetupJob(
    jobID: String,
    platform: DevicePlatform,
    stream: AsyncThrowingStream<TrailObserved<TrailPlatformSetupSnapshot>, any Error>,
    waitForInterrupt: @escaping @Sendable () async -> Void,
    onProgress: @escaping @Sendable (String) async -> Void
) async throws -> SetupFollowResult {
    try await withThrowingTaskGroup(of: SetupFollowResult.self) { group in
        group.addTask {
            for try await observed in stream {
                switch observed {
                case let .value(snapshot, _), let .event(snapshot, _):
                    guard let entry = snapshot.platforms.first(where: { $0.platform == platform }) else {
                        return .lost
                    }
                    guard let job = entry.job, job.id == jobID else {
                        // The daemon clears a finished job once detection reads the platform ready.
                        return entry.job == nil && entry.status == .ready ? .clearedReady : .lost
                    }
                    if job.outcome != nil { return .finished(job) }
                    await onProgress(SetupText.progress(of: job, entry: entry))
                case .stale:
                    await onProgress("Reconnecting…")
                case .current, .dropped, .resynchronized:
                    break
                }
            }
            return .lost
        }
        group.addTask {
            await waitForInterrupt()
            try Task.checkCancellation()
            return .detached
        }
        let first = try await group.next() ?? .lost
        group.cancelAll()
        do {
            while try await group.next() != nil {}
        } catch is CancellationError {
            // The loser of the race was cancelled on purpose; nothing is lost.
        }
        return first
    }
}
