import Foundation
import TrailClient
import TrailInstallation
import TrailLogging
import TrailAgentSetup

/// Global iOS Simulator slim-boot profile setting stored in the daemon (`simulator-profile.json`).
protocol DesktopGlobalSimulatorProfileServicing: Sendable {
    func globalSimulatorProfile() async throws -> TrailSimulatorProfile
    func setGlobalSimulatorSlim(enabled: Bool) async throws -> TrailSimulatorProfile
}

extension TrailDesktopService: DesktopGlobalSimulatorProfileServicing {
    func globalSimulatorProfile() async throws -> TrailSimulatorProfile {
        try await client.simulatorProfile(deviceID: nil, bundleID: nil)
    }

    func setGlobalSimulatorSlim(enabled: Bool) async throws -> TrailSimulatorProfile {
        try await client.changeSimulatorProfile(.setSlim(enabled: enabled), deviceID: nil)
    }
}

/// Repairs a device's missing host frame configuration (e.g. writing AVD `skin.*` lines after backup).
protocol DesktopDeviceFrameRepairServicing: Sendable {
    func repairDeviceFrame(deviceID: String) async throws -> DeviceShellFrameRepairReport
}

extension TrailDesktopService: DesktopDeviceFrameRepairServicing {
    func repairDeviceFrame(deviceID: String) async throws -> DeviceShellFrameRepairReport {
        try await client.repairDeviceFrame(deviceID: deviceID, confirm: true)
    }
}

/// Reads, updates and watches Trail's MCP + Skill integrations in supported coding agents.
/// `TrailAgentSetup` follows the same rules as `trail integrations`, so both read each other's work.
protocol DesktopAgentIntegrationServicing: Sendable {
    var trailExecutablePath: String { get }
    func snapshots() -> [DesktopAgentIntegrationSnapshot]
    /// Installs the `trail` command link when it is missing, so the path agents get is the one that
    /// survives an update. Runs before the first registration; never throws (a link that cannot be
    /// installed is logged and the registration uses the next stable path).
    func ensureCommandLink() async
    func connect(_ agent: DesktopAgentKind, replacingAnotherTrail: Bool) async throws -> DesktopAgentIntegrationSnapshot
    func disconnect(_ agent: DesktopAgentKind) async throws -> DesktopAgentIntegrationSnapshot
    func updateSkill(_ agent: DesktopAgentKind) async throws -> DesktopAgentIntegrationSnapshot
    /// Deletes the folder or link in the way, with no backup, and installs the Trail skills.
    func replaceSkill(_ agent: DesktopAgentKind) async throws -> DesktopAgentIntegrationSnapshot
    /// At launch: installs the current skills for each agent connected to this Trail whose skills are
    /// outdated. A failure is logged; the Update Skill button stays.
    func updateOutdatedSkills() async
    /// Emits whenever any watched agent config or skill folder changes on disk (CLI, agent or manual edit).
    func observeChanges() -> AsyncStream<Void>
}

extension DesktopAgentIntegrationServicing {
    func connect(_ agent: DesktopAgentKind) async throws -> DesktopAgentIntegrationSnapshot {
        try await connect(agent, replacingAnotherTrail: false)
    }
}

private struct AgentRegistrationError: LocalizedError {
    let message: LocalizedStringResource

    init(_ refusal: TrailMCPRegistration.ChangeRefused) {
        message = switch refusal {
        case .customSettings: "settings.agents.custom_registration"
        case .anotherInstallation: "settings.agents.disconnect_elsewhere"
        case .destinationUnavailable: "settings.agents.command_unavailable"
        }
    }

    var errorDescription: String? { String(localized: message) }
}

struct TrailDesktopAgentIntegrationService: DesktopAgentIntegrationServicing {
    let home: URL
    let environment: [String: String]
    /// The `trail` bundled in the app; the stable path agents get is derived from it on every use.
    let bundledCLIPath: String
    let runner: TrailMCPRegistration.Runner

    init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        trailExecutablePath: String = Self.resolveBundledCLIPath(),
        runner: @escaping TrailMCPRegistration.Runner = Self.guiSafeAgentCLIRunner
    ) {
        self.home = home
        self.environment = environment
        self.bundledCLIPath = trailExecutablePath
        self.runner = runner
    }

    /// The path an agent should start: the command link when it points at this app's `trail`,
    /// otherwise the bundled binary. Read again each time, so a link installed meanwhile is used.
    var trailExecutablePath: String {
        let bundled = URL(fileURLWithPath: bundledCLIPath)
        return TrailStableExecutable.current(
            link: TrailCommandLink(home: home, environment: environment, executable: bundled),
            invoked: bundled,
            current: bundled
        ).path
    }

    func snapshots() -> [DesktopAgentIntegrationSnapshot] {
        DesktopAgentKind.allCases.map { snapshot(for: $0) }
    }

    func ensureCommandLink() async {
        await Task.detached(priority: .userInitiated) { [home, environment, bundledCLIPath] in
            let bundled = URL(fileURLWithPath: bundledCLIPath)
            TrailStableExecutable.ensureCommandLink(
                link: TrailCommandLink(home: home, environment: environment, executable: bundled),
                invoked: bundled,
                current: bundled
            )
        }.value
    }

    func connect(_ agent: DesktopAgentKind, replacingAnotherTrail: Bool) async throws -> DesktopAgentIntegrationSnapshot {
        try await Task.detached(priority: .userInitiated) { [home, environment, bundledCLIPath, trailExecutablePath, runner] in
            let registration: TrailMCPRegistration.State
            do {
                let executable = URL(fileURLWithPath: trailExecutablePath).resolvingSymlinksInPath()
                guard !TrailCommandLink.isTranslocated(executable),
                    executable.path == URL(fileURLWithPath: bundledCLIPath).resolvingSymlinksInPath().path
                else {
                    throw TrailMCPRegistration.ChangeRefused.destinationUnavailable
                }
                registration = try TrailMCPRegistration.register(
                    for: agent.trailAgent,
                    home: home,
                    environment: environment,
                    trailExecutable: trailExecutablePath,
                    replacingAnotherTrail: replacingAnotherTrail,
                    run: runner
                )
            } catch let refusal as TrailMCPRegistration.ChangeRefused {
                throw AgentRegistrationError(refusal)
            }
            guard registration == .registered else {
                // An existing registration also owns the skill files in this agent's folder.
                return Self.readSnapshot(
                    for: agent, home: home, environment: environment, trailExecutable: trailExecutablePath
                )
            }
            // Installing the skill is paired with connecting; leave a foreign user-managed folder alone.
            let currentSkill = TrailSkillInstallation.state(
                for: agent.trailAgent,
                home: home,
                environment: environment
            )
            if case .foreign = currentSkill {
                DesktopLog.application.debug(
                    "Leaving foreign skill folder untouched during agent connect agent=\(agent.rawValue, privacy: .private)"
                )
            } else {
                _ = try TrailSkillInstallation.install(
                    for: agent.trailAgent,
                    home: home,
                    environment: environment
                )
            }
            return Self.readSnapshot(
                for: agent,
                home: home,
                environment: environment,
                trailExecutable: trailExecutablePath
            )
        }.value
    }

    func disconnect(_ agent: DesktopAgentKind) async throws -> DesktopAgentIntegrationSnapshot {
        try await Task.detached(priority: .userInitiated) { [home, environment, trailExecutablePath, runner] in
            let registration: TrailMCPRegistration.State
            do {
                registration = try TrailMCPRegistration.unregister(
                    for: agent.trailAgent,
                    home: home,
                    environment: environment,
                    trailExecutable: trailExecutablePath,
                    run: runner
                )
            } catch let refusal as TrailMCPRegistration.ChangeRefused {
                throw AgentRegistrationError(refusal)
            }
            guard registration == .notRegistered else {
                return Self.readSnapshot(
                    for: agent, home: home, environment: environment, trailExecutable: trailExecutablePath
                )
            }
            let currentSkill = TrailSkillInstallation.state(
                for: agent.trailAgent,
                home: home,
                environment: environment
            )
            if case .foreign = currentSkill {
                DesktopLog.application.debug(
                    "Leaving foreign skill folder untouched during agent disconnect agent=\(agent.rawValue, privacy: .private)"
                )
            } else {
                _ = try TrailSkillInstallation.remove(
                    for: agent.trailAgent,
                    home: home,
                    environment: environment
                )
            }
            return Self.readSnapshot(
                for: agent,
                home: home,
                environment: environment,
                trailExecutable: trailExecutablePath
            )
        }.value
    }

    func updateSkill(_ agent: DesktopAgentKind) async throws -> DesktopAgentIntegrationSnapshot {
        try await Task.detached(priority: .userInitiated) { [home, environment, trailExecutablePath] in
            _ = try TrailSkillInstallation.install(
                for: agent.trailAgent,
                home: home,
                environment: environment
            )
            return Self.readSnapshot(
                for: agent,
                home: home,
                environment: environment,
                trailExecutable: trailExecutablePath
            )
        }.value
    }

    func replaceSkill(_ agent: DesktopAgentKind) async throws -> DesktopAgentIntegrationSnapshot {
        try await Task.detached(priority: .userInitiated) { [home, environment, trailExecutablePath] in
            _ = try TrailSkillInstallation.install(
                for: agent.trailAgent,
                home: home,
                environment: environment,
                replacingForeign: true
            )
            return Self.readSnapshot(
                for: agent,
                home: home,
                environment: environment,
                trailExecutable: trailExecutablePath
            )
        }.value
    }

    func updateOutdatedSkills() async {
        await Task.detached(priority: .utility) { [home, environment, trailExecutablePath] in
            for agent in DesktopAgentKind.allCases {
                do {
                    try TrailSkillInstallation.updateIfOutdated(
                        for: agent.trailAgent,
                        home: home,
                        environment: environment,
                        trailExecutable: trailExecutablePath
                    )
                } catch {
                    DesktopLog.application.debug(
                        "Skill update at launch failed agent=\(agent.rawValue, privacy: .private) error=\(error.localizedDescription, privacy: .private)"
                    )
                }
            }
        }.value
    }

    func observeChanges() -> AsyncStream<Void> {
        let watchedURLs = Self.watchedPaths(home: home, environment: environment)
        return AsyncStream { continuation in
            let watcher = AgentConfigDirectoryWatcher(urls: watchedURLs) {
                continuation.yield(())
            }
            watcher.start()
            continuation.onTermination = { _ in
                watcher.stop()
            }
        }
    }

    private func snapshot(for agent: DesktopAgentKind) -> DesktopAgentIntegrationSnapshot {
        Self.readSnapshot(
            for: agent,
            home: home,
            environment: environment,
            trailExecutable: trailExecutablePath
        )
    }

    private static func readSnapshot(
        for agent: DesktopAgentKind,
        home: URL,
        environment: [String: String],
        trailExecutable: String
    ) -> DesktopAgentIntegrationSnapshot {
        let rawMCP = TrailMCPRegistration.state(
            for: agent.trailAgent,
            home: home,
            environment: environment,
            trailExecutable: trailExecutable
        )
        let rawSkill = TrailSkillInstallation.state(
            for: agent.trailAgent,
            home: home,
            environment: environment
        )
        return DesktopAgentIntegrationSnapshot(
            agent: agent,
            mcpState: mapMCP(rawMCP),
            skillState: mapSkill(rawSkill),
            isDetected: agent.trailAgent.isDetected(home: home, environment: environment)
        )
    }

    private static func mapMCP(_ state: TrailMCPRegistration.State) -> DesktopAgentMCPState {
        switch state {
        case .notRegistered: .notRegistered
        case .registered: .registered
        case .customized: .customized
        case let .registeredElsewhere(command): .registeredElsewhere(command)
        case let .unreadable(reason): .unreadable(reason)
        }
    }

    private static func mapSkill(_ state: TrailSkillInstallation.State) -> DesktopAgentSkillState {
        switch state {
        case .notInstalled: .notInstalled
        case .installed: .installed
        case .outdated: .outdated
        case let .foreign(reason): .foreign(reason)
        }
    }

    /// Resolves the `trail` CLI bundled inside `Trail.app/Contents/MacOS/trail`.
    static func resolveBundledCLIPath(bundle: Bundle = .main) -> String {
        if let auxiliary = bundle.url(forAuxiliaryExecutable: "trail") {
            return auxiliary.resolvingSymlinksInPath().path
        }
        if let executable = bundle.executableURL {
            let sibling = executable.deletingLastPathComponent().appendingPathComponent("trail")
            return sibling.resolvingSymlinksInPath().path
        }
        return "/Applications/Trail.app/Contents/MacOS/trail"
    }

    private static func watchedPaths(home: URL, environment: [String: String]) -> [URL] {
        var urls: [URL] = [home]
        for agent in TrailAgent.allCases {
            let dir = agent.configurationDirectory(home: home, environment: environment)
            urls.append(dir)
            urls.append(dir.appendingPathComponent("skills", isDirectory: true))
            urls.append(TrailSkillInstallation.directory(for: agent, home: home, environment: environment))
        }
        urls.append(home.appendingPathComponent(".claude.json"))
        urls.append(TrailAgent.codex.configurationDirectory(home: home, environment: environment).appendingPathComponent("config.toml"))
        return urls
    }

    /// Runs an agent CLI (`claude`, `codex`) with an augmented `PATH` so GUI launches from Finder
    /// or Dock (which do not load `~/.zshrc`) still locate Homebrew, npm and `~/.local/bin` CLIs.
    static let guiSafeAgentCLIRunner: TrailMCPRegistration.Runner = { program, arguments in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [program] + arguments
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = augmentedPATH(base: env["PATH"])
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private static func augmentedPATH(base: String?) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var segments: [String] = []
        if let base, !base.isEmpty {
            segments.append(contentsOf: base.split(separator: ":").map(String.init))
        }
        let standardCandidates = [
            "\(home)/.local/bin",
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.volta/bin",
            "\(home)/.asdf/shims",
            "\(home)/.mise/shims",
            "\(home)/.bun/bin",
            "/usr/bin",
            "/bin",
        ]
        for candidate in standardCandidates where !segments.contains(candidate) {
            segments.append(candidate)
        }
        return segments.joined(separator: ":")
    }
}

/// Lightweight vnode watcher for files and directories (agent config/skill files, the daemon
/// registry). Emits coalesced notifications without polling whenever an external process edits them.
final class AgentConfigDirectoryWatcher: @unchecked Sendable {
    private let urls: [URL]
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "app.vivaz.trail.desktop.settings.agent-watcher")
    private var sources: [DispatchSourceFileSystemObject] = []
    private var debounceWork: DispatchWorkItem?
    private var stopped = false

    init(urls: [URL], onChange: @escaping @Sendable () -> Void) {
        self.urls = urls
        self.onChange = onChange
    }

    func start() {
        queue.async { [self] in
            guard !stopped else { return }
            rebuildSources()
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            debounceWork?.cancel()
            debounceWork = nil
            cancelSources()
        }
    }

    private func rebuildSources() {
        cancelSources()
        for url in urls {
            let fd = open(url.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete, .attrib, .extend],
                queue: queue
            )
            source.setEventHandler { [weak self] in
                self?.scheduleRefresh()
            }
            source.setCancelHandler {
                close(fd)
            }
            sources.append(source)
            source.resume()
        }
    }

    private func scheduleRefresh() {
        guard !stopped else { return }
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            // Re-attach descriptors in case atomic writes replaced an inode.
            self.rebuildSources()
            self.onChange()
        }
        debounceWork = work
        queue.asyncAfter(deadline: .now() + .milliseconds(200), execute: work)
    }

    private func cancelSources() {
        for source in sources {
            source.cancel()
        }
        sources.removeAll()
    }
}
