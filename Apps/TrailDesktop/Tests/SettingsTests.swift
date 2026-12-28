import Foundation
import Testing
import TrailClient
import TrailInstallation
import TrailAgentSetup
@testable import TrailDesktop

@Suite("Desktop Settings")
struct SettingsTests {
    @Test("Quit Trail alert remembers its devices checkbox")
    func quitTrailAlertMemoryRoundTrip() {
        let suiteName = "app.vivaz.trail.tests.settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(QuitTrailAlertMemory.lastCheckboxChoice(in: defaults) == false)
        QuitTrailAlertMemory.saveLastCheckboxChoice(true, to: defaults)
        #expect(QuitTrailAlertMemory.lastCheckboxChoice(in: defaults) == true)
    }

    @Test("Quit settings follow the daemon's pushes and change through it")
    @MainActor
    func quitSettingsFollowAndChange() async throws {
        let service = FakeQuitSettingsService()
        let controller = DesktopSettingsController(
            launchAtLoginService: FakeLaunchAtLoginService(currentStatus: .disabled),
            quitSettingsService: service,
            agentService: FakeAgentIntegrationService()
        )
        #expect(controller.quitSettings == .default)

        controller.startFollowingQuitSettings()
        service.push(TrailQuitSettings(keepInMenuBar: false, devicesOnQuit: .shutDown))
        try await waitUntil { controller.quitSettings.keepInMenuBar == false }
        #expect(controller.quitSettings.devicesOnQuit == .shutDown)

        controller.setKeepInMenuBar(true)
        #expect(controller.shownQuitSettings.keepInMenuBar == true)
        try await waitUntil { controller.pendingQuitSettings == nil }
        #expect(controller.quitSettings.keepInMenuBar == true)
        #expect(service.changes.last?.keepInMenuBar == true)
        #expect(service.changes.last?.devicesOnQuit == nil)

        service.shouldFail = true
        controller.setQuitDevicesPolicy(.keepRunning)
        try await waitUntil { controller.pendingQuitSettings == nil }
        #expect(controller.quitSettings.devicesOnQuit == .shutDown)
        #expect(controller.quitSettingsError?.key == "settings.general.quit.error")
    }

    @Test("Toolsets: draft, discard and apply send the whole draft once")
    @MainActor
    func toolsetsDraftDiscardApply() async throws {
        let service = FakeToolsetsService()
        let controller = ToolsetsSettingsController(service: service, appliedDisplay: .milliseconds(20))
        controller.startFollowing()
        service.push([.basic, .network])
        try await waitUntil { controller.applied == [.basic, .network] }
        #expect(controller.draft == [.basic, .network])
        #expect(!controller.hasPending)

        controller.set(.logs, enabled: true)
        controller.set(.network, enabled: false)
        controller.set(.basic, enabled: false)
        #expect(controller.draft == [.basic, .logs])
        #expect(controller.isPending(.logs) && controller.isPending(.network) && !controller.isPending(.basic))

        controller.discard()
        #expect(controller.draft == [.basic, .network])

        controller.set(.logs, enabled: true)
        controller.apply()
        #expect(controller.phase == .applying)
        try await waitUntil { controller.phase == .applied }
        #expect(service.changes == [[.basic, .network, .logs]])
        #expect(controller.applied == [.basic, .network, .logs])
        #expect(!controller.hasPending)
        try await waitUntil { controller.phase == .idle }
    }

    @Test("Toolsets: nothing is editable or sendable before the first snapshot")
    @MainActor
    func toolsetsIgnoredBeforeFirstSnapshot() async throws {
        let service = FakeToolsetsService()
        let controller = ToolsetsSettingsController(service: service)
        controller.startFollowing()
        #expect(!controller.hasLoaded)

        controller.set(.logs, enabled: true)
        controller.apply()
        #expect(controller.draft == [.basic])
        #expect(controller.phase == .idle)
        #expect(service.changes.isEmpty)

        service.push([.basic, .network])
        try await waitUntil { controller.hasLoaded }
        controller.set(.logs, enabled: true)
        #expect(controller.draft == [.basic, .network, .logs])
    }

    @Test("Toolsets: a change from outside keeps the pending draft; a failure keeps it too")
    @MainActor
    func toolsetsOutsideChangeAndFailure() async throws {
        let service = FakeToolsetsService()
        let controller = ToolsetsSettingsController(service: service)
        controller.startFollowing()
        service.push([.basic])
        try await waitUntil { controller.applied == [.basic] }

        // Without an edit the draft follows the daemon.
        service.push([.basic, .inspector])
        try await waitUntil { controller.draft == [.basic, .inspector] }

        // With an edit it stays; the dots recompute against the new applied set.
        controller.set(.capture, enabled: true)
        service.push([.basic, .inspector, .capture])
        try await waitUntil { controller.applied == [.basic, .inspector, .capture] }
        #expect(controller.draft == [.basic, .inspector, .capture])
        controller.set(.advanced, enabled: true)
        service.push([.basic, .capture])
        try await waitUntil { controller.applied == [.basic, .capture] }
        #expect(controller.draft == [.basic, .inspector, .capture, .advanced])
        #expect(controller.isPending(.inspector) && controller.isPending(.advanced) && !controller.isPending(.capture))

        service.shouldFail = true
        controller.apply()
        try await waitUntil { controller.phase == .failed }
        #expect(controller.draft == [.basic, .inspector, .capture, .advanced])
        #expect(controller.applied == [.basic, .capture])

        service.shouldFail = false
        controller.apply()
        try await waitUntil { controller.phase == .applied }
        #expect(service.changes.last == [.basic, .inspector, .capture, .advanced])
    }

    @Test("DesktopManualMCPConfiguration quotes paths with spaces and builds valid JSON")
    func manualMCPConfiguration() throws {
        let simple = DesktopManualMCPConfiguration(executablePath: "/Applications/Trail.app/Contents/MacOS/trail")
        #expect(simple.command == "/Applications/Trail.app/Contents/MacOS/trail mcp")

        let spaced = DesktopManualMCPConfiguration(executablePath: "/Applications/My Trail/trail")
        #expect(spaced.command == "\"/Applications/My Trail/trail\" mcp")

        let data = Data(spaced.json.utf8)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let servers = try #require(root["mcpServers"] as? [String: Any])
        let trail = try #require(servers["trail"] as? [String: Any])
        #expect(trail["command"] as? String == "/Applications/My Trail/trail")
        #expect(trail["args"] as? [String] == ["mcp"])
    }

    @Test("Launch at Login updates status and surfaces errors cleanly")
    @MainActor
    func launchAtLoginController() {
        let service = FakeLaunchAtLoginService(currentStatus: .disabled)
        let controller = DesktopSettingsController(
            launchAtLoginService: service,
            simulatorProfileService: nil,
            agentService: FakeAgentIntegrationService()
        )

        #expect(controller.launchAtLoginStatus == .disabled)
        controller.setLaunchAtLogin(true)
        #expect(controller.launchAtLoginStatus == .enabled)
        #expect(controller.launchAtLoginError == nil)

        service.shouldFail = true
        controller.setLaunchAtLogin(false)
        #expect(controller.launchAtLoginError?.key == "settings.general.launch_at_login.error")
        #expect(controller.launchAtLoginStatus == .enabled)

        controller.openLoginItemsSettings()
        #expect(service.openedLoginItemsCount == 1)
    }

    @Test("Global iOS Simulator slim toggle updates daemon setting and recovers on failure")
    @MainActor
    func globalSimulatorSlimToggle() async throws {
        let profileService = FakeGlobalSimulatorProfileService(slimEnabled: true)
        let controller = DesktopSettingsController(
            launchAtLoginService: FakeLaunchAtLoginService(currentStatus: .disabled),
            simulatorProfileService: profileService,
            agentService: FakeAgentIntegrationService()
        )

        await controller.refreshGlobalSimulatorProfile()
        #expect(controller.globalSimulatorSlimEnabled == true)

        controller.setGlobalSimulatorSlim(false)
        #expect(controller.pendingSimulatorSlim == false)
        try await waitUntil { controller.pendingSimulatorSlim == nil }
        #expect(controller.globalSimulatorSlimEnabled == false)
        #expect(controller.simulatorSlimError == nil)

        profileService.shouldFail = true
        controller.setGlobalSimulatorSlim(true)
        try await waitUntil { controller.pendingSimulatorSlim == nil }
        #expect(controller.globalSimulatorSlimEnabled == false)
        #expect(controller.simulatorSlimError?.key == "settings.platforms.ios.slim.error")
    }

    @Test("Wi-Fi on plug follows the daemon's push and a change from here lands there")
    @MainActor
    func wirelessOnPlugFollowsPush() async throws {
        let service = FakePhysicalPreferencesService()
        let controller = DesktopSettingsController(
            launchAtLoginService: FakeLaunchAtLoginService(currentStatus: .disabled),
            physicalPreferencesService: service,
            agentService: FakeAgentIntegrationService()
        )
        controller.activate(owner: .settingsWindow)
        defer { controller.deactivate(owner: .settingsWindow) }
        // The snapshot on subscribing is the first reading.
        try await waitUntil { controller.turnsOnWirelessWhenPlugged == false }

        // Changed elsewhere (CLI, another Desktop): the switch follows without a read.
        service.push(true)
        try await waitUntil { controller.turnsOnWirelessWhenPlugged == true }

        controller.setWirelessOnPlug(false)
        try await waitUntil { controller.pendingWirelessOnPlug == nil }
        #expect(service.setValues == [false])
        #expect(controller.turnsOnWirelessWhenPlugged == false)

        service.shouldFail = true
        controller.setWirelessOnPlug(true)
        try await waitUntil { controller.wirelessOnPlugError != nil }
        #expect(controller.wirelessOnPlugError?.key == "settings.platforms.wireless_on_plug.error")
        #expect(controller.turnsOnWirelessWhenPlugged == false)
    }

    @Test("Two quick changes of the Wi-Fi preference: only the last answer applies, in any order")
    @MainActor
    func wirelessOnPlugLatestChangeWins() async throws {
        let service = FakePhysicalPreferencesService()
        service.holdsChanges = true
        let controller = DesktopSettingsController(
            launchAtLoginService: FakeLaunchAtLoginService(currentStatus: .disabled),
            physicalPreferencesService: service,
            agentService: FakeAgentIntegrationService()
        )
        controller.activate(owner: .settingsWindow)
        defer { controller.deactivate(owner: .settingsWindow) }
        try await waitUntil { controller.turnsOnWirelessWhenPlugged == false }

        controller.setWirelessOnPlug(true)
        controller.setWirelessOnPlug(false)
        try await waitUntil { service.requestCount == 2 }
        // The second answers first; the first, late, must neither apply nor clear anything.
        service.release(false)
        try await waitUntil { controller.pendingWirelessOnPlug == nil }
        service.release(true)
        try await Task.sleep(for: .milliseconds(50))
        #expect(controller.turnsOnWirelessWhenPlugged == false)
        #expect(controller.pendingWirelessOnPlug == nil)
    }

    @Test("Agent integration controller toggles, updates skills and reacts to live file pushes")
    @MainActor
    func agentIntegrationControllerLifecycle() async throws {
        let agentService = FakeAgentIntegrationService()
        let controller = DesktopSettingsController(
            launchAtLoginService: FakeLaunchAtLoginService(currentStatus: .disabled),
            simulatorProfileService: nil,
            agentService: agentService
        )
        controller.activate(owner: .settingsWindow)
        defer { controller.deactivate(owner: .settingsWindow) }

        controller.toggleAgent(.claudeCode, to: true)
        try await waitUntil { controller.pendingAgentToggles[.claudeCode] == nil }
        let claude = try #require(controller.agentSnapshots.first { $0.agent == .claudeCode })
        #expect(claude.isRegisteredToThisTrail)
        #expect(claude.skillState == .installed)

        // Simulate external CLI change making Codex connected with an outdated skill.
        agentService.setSnapshot(
            DesktopAgentIntegrationSnapshot(
                agent: .codex,
                mcpState: .registered,
                skillState: .outdated
            )
        )
        agentService.emitChange()
        try await waitUntil {
            controller.agentSnapshots.first { $0.agent == .codex }?.needsSkillUpdate == true
        }

        controller.updateSkill(for: .codex)
        try await waitUntil { !controller.busyAgentActions.contains(.codex) }
        let codex = try #require(controller.agentSnapshots.first { $0.agent == .codex })
        #expect(codex.skillState == .installed)
        #expect(!codex.needsSkillUpdate)
    }

    @Test("each command push describes this Desktop's link and never relays another host's path")
    func localCommandLinkPerspective() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let app = home.appendingPathComponent("Trail.app/Contents/MacOS/trail")
        let other = home.appendingPathComponent("Trail Other.app/Contents/MacOS/trail")
        defer { try? FileManager.default.removeItem(at: home) }
        for executable in [app, other] {
            try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }
        let environment = [TrailCommandLink.directoryEnvironmentKey: home.appendingPathComponent("bin").path]
        let local = TrailCommandLink(home: home, environment: environment, development: true, executable: app)
        let daemon = TrailCommandLink(home: home, environment: environment, development: true, executable: other)
        let (upstream, push) = AsyncThrowingStream<TrailObserved<CommandLinkState>, any Error>.makeStream()
        var updates = TrailDesktopService.localCommandLinkUpdates(upstream, link: local).makeAsyncIterator()
        defer { push.finish() }

        try daemon.install()
        push.yield(.value(CommandLinkState(link: daemon), revision: 1))
        guard case let .value(first)? = try await updates.next() else { Issue.record("Missing snapshot"); return }
        #expect(first.state == .pointsToAnotherTrail)
        #expect(first.target == other.path)

        try local.install(replacingAnotherTrail: true)
        push.yield(.value(CommandLinkState(link: daemon), revision: 2))
        guard case let .value(second)? = try await updates.next() else { Issue.record("Missing change"); return }
        #expect(second.state == .pointsHere)
        #expect(second.target == app.path)

        push.yield(.current)
        guard case .current? = try await updates.next() else { Issue.record("Missing current marker"); return }
        try local.remove()
        let remote = CommandLinkState(
            location: "/remote/bin/trail", state: .pointsHere, target: "/remote/trail",
            targetExists: true, targetVersion: "1.2.3", channel: .standalone, message: "remote"
        )
        push.yield(.value(remote, revision: 3))
        guard case let .value(third)? = try await updates.next() else { Issue.record("Missing removal"); return }
        #expect(third == CommandLinkState(link: local))
        #expect(third.state == .absent)
    }

    @Test("adding Desktop leaves another installation's agent and skill alone")
    func addingDesktopPreservesAgent() async throws {
        let agent = try ConfiguredClaudeCode(#"{"mcpServers":{"trail":{"command":"/other/trail","args":["mcp"]}}}"#)
        defer { agent.remove() }
        let snapshot = try await agent.service.connect(.claudeCode)
        #expect(snapshot.mcpState == .registeredElsewhere("/other/trail"))
        #expect(snapshot.skillState == .notInstalled)
        #expect(try agent.configuration() == agent.original)
    }

    @Test("adding Desktop refuses to change custom MCP settings and says where to change them")
    func addingDesktopPreservesCustomSettings() async throws {
        let agent = try ConfiguredClaudeCode(
            #"{"mcpServers":{"trail":{"command":"/other/trail","args":["mcp"],"env":{"LANG":"C"}}}}"#
        )
        defer { agent.remove() }
        do {
            _ = try await agent.service.connect(.claudeCode)
            Issue.record("Custom settings must be refused")
        } catch {
            #expect(error.localizedDescription == String(localized: "settings.agents.custom_registration"))
        }
        let snapshot = agent.service.snapshots().first { $0.agent == .claudeCode }
        #expect(snapshot?.mcpState == .customized)
        #expect(snapshot?.skillState == .notInstalled)
        #expect(try agent.configuration() == agent.original)
    }

    @Test("Use This Trail passes explicit consent without changing the terminal link")
    @MainActor
    func explicitRepoint() async throws {
        let agentService = FakeAgentIntegrationService()
        agentService.setSnapshot(
            DesktopAgentIntegrationSnapshot(agent: .codex, mcpState: .registeredElsewhere("/other/trail"), skillState: .installed)
        )
        let controller = DesktopSettingsController(
            launchAtLoginService: FakeLaunchAtLoginService(currentStatus: .disabled),
            simulatorProfileService: nil, agentService: agentService
        )
        controller.refreshAgents()
        controller.repointMCP(for: .codex)
        try await waitUntil { !controller.busyAgentActions.contains(.codex) }
        #expect(agentService.events == ["repoint codex"])
        #expect(controller.agentSnapshots.first { $0.agent == .codex }?.mcpState == .registered)
    }

    @Test("Turning a client on installs the command link before the first registration")
    @MainActor
    func toggleAgentInstallsLinkBeforeRegistering() async throws {
        let agentService = FakeAgentIntegrationService()
        let controller = DesktopSettingsController(
            launchAtLoginService: FakeLaunchAtLoginService(currentStatus: .disabled),
            simulatorProfileService: nil,
            agentService: agentService
        )

        controller.toggleAgent(.claudeCode, to: true)
        try await waitUntil { controller.pendingAgentToggles[.claudeCode] == nil }
        #expect(agentService.events == ["ensureCommandLink", "connect claude-code"])

        // Turning it off never touches the link.
        controller.toggleAgent(.claudeCode, to: false)
        try await waitUntil { controller.pendingAgentToggles[.claudeCode] == nil }
        #expect(agentService.events == ["ensureCommandLink", "connect claude-code", "disconnect claude-code"])
    }

    @Test("The controller follows while any owner is active and stops when the last one leaves")
    @MainActor
    func activationIsCountedByOwner() async throws {
        let agentService = FakeAgentIntegrationService()
        let controller = DesktopSettingsController(
            launchAtLoginService: FakeLaunchAtLoginService(currentStatus: .disabled),
            simulatorProfileService: nil,
            agentService: agentService
        )
        #expect(controller.activeOwners.isEmpty)

        controller.activate(owner: .settingsWindow)
        controller.activate(owner: .onboarding)
        // A window becomes key many times: the same owner twice is still one owner.
        controller.activate(owner: .onboarding)
        #expect(controller.activeOwners == [.settingsWindow, .onboarding])
        try await Task.sleep(for: .milliseconds(50))

        // One owner leaving does not stop the follow: a push still reaches the snapshots.
        controller.deactivate(owner: .settingsWindow)
        #expect(controller.activeOwners == [.onboarding])
        agentService.setSnapshot(
            DesktopAgentIntegrationSnapshot(agent: .codex, mcpState: .registered, skillState: .installed, isDetected: true)
        )
        agentService.emitChange()
        try await waitUntil {
            controller.agentSnapshots.first { $0.agent == .codex }?.isConnected == true
        }

        // The last owner leaving stops it: the next push is not read.
        controller.deactivate(owner: .onboarding)
        #expect(controller.activeOwners.isEmpty)
        try await Task.sleep(for: .milliseconds(50))
        agentService.setSnapshot(
            DesktopAgentIntegrationSnapshot(agent: .codex, mcpState: .notRegistered, skillState: .notInstalled)
        )
        agentService.emitChange()
        try await Task.sleep(for: .milliseconds(100))
        #expect(controller.agentSnapshots.first { $0.agent == .codex }?.isConnected == true)

        // Deactivating an owner that never activated changes nothing.
        controller.deactivate(owner: .settingsWindow)
        #expect(controller.activeOwners.isEmpty)
    }

    @Test("The agent service marks an agent as detected when its folder exists")
    func snapshotCarriesDetection() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("trail-agents-\(UUID().uuidString)")
        let claudeFolder = home.appendingPathComponent("claude-config")
        try FileManager.default.createDirectory(at: claudeFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let service = TrailDesktopAgentIntegrationService(
            home: home,
            environment: ["CLAUDE_CONFIG_DIR": claudeFolder.path, "PATH": ""],
            trailExecutablePath: "/Applications/Trail.app/Contents/MacOS/trail",
            runner: { _, _ in (0, "") }
        )
        let claude = try #require(service.snapshots().first { $0.agent == .claudeCode })
        #expect(claude.isDetected)
    }

    @Test("Replacing a foreign skill goes through the service and the row shows the installed state")
    @MainActor
    func replaceForeignSkill() async throws {
        let agentService = FakeAgentIntegrationService()
        agentService.setSnapshot(
            DesktopAgentIntegrationSnapshot(agent: .codex, mcpState: .registered, skillState: .foreign("a folder"))
        )
        let controller = DesktopSettingsController(
            launchAtLoginService: FakeLaunchAtLoginService(currentStatus: .disabled),
            simulatorProfileService: nil,
            agentService: agentService
        )
        controller.refreshAgents()
        #expect(controller.agentSnapshots.first { $0.agent == .codex }?.foreignSkillReason != nil)

        controller.replaceSkill(for: .codex)
        try await waitUntil { !controller.busyAgentActions.contains(.codex) }
        #expect(agentService.events == ["replaceSkill codex"])
        #expect(controller.agentSnapshots.first { $0.agent == .codex }?.skillState == .installed)
    }

    @Test("At launch the service updates outdated skills of an agent connected to this Trail and nothing else")
    func updatesOutdatedSkillsAtLaunch() async throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appendingPathComponent("trail-launch-\(UUID().uuidString)")
        let claudeFolder = home.appendingPathComponent("claude-config")
        let codexFolder = home.appendingPathComponent("codex-home")
        try manager.createDirectory(at: claudeFolder, withIntermediateDirectories: true)
        try manager.createDirectory(at: codexFolder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: home) }
        let executable = "/Applications/Trail.app/Contents/MacOS/trail"
        let environment = ["CLAUDE_CONFIG_DIR": claudeFolder.path, "CODEX_HOME": codexFolder.path, "PATH": ""]
        let service = TrailDesktopAgentIntegrationService(
            home: home, environment: environment, trailExecutablePath: executable, runner: { _, _ in (0, "") }
        )
        // Claude Code: connected to this Trail, with the skill of an older version.
        try Data(#"{"mcpServers":{"trail":{"command":"\#(executable)","args":["mcp"]}}}"#.utf8)
            .write(to: claudeFolder.appendingPathComponent(".claude.json"))
        let claudeSkill = TrailSkillInstallation.directory(for: .claudeCode, home: home, environment: environment)
        try manager.createDirectory(at: claudeSkill, withIntermediateDirectories: true)
        try Data("Written by Trail; `trail integrations install-skill` replaces it.\n".utf8)
            .write(to: claudeSkill.appendingPathComponent(".trail-skill"))
        try Data("old".utf8).write(to: claudeSkill.appendingPathComponent("SKILL.md"))
        // Codex: connected to another Trail, with an outdated skill.
        try Data("[mcp_servers.trail]\ncommand = \"/other/trail\"\nargs = [\"mcp\"]\n".utf8)
            .write(to: codexFolder.appendingPathComponent("config.toml"))
        try TrailSkillInstallation.install(for: .codex, home: home, environment: environment)
        let codexSkill = TrailSkillInstallation.directory(for: .codex, home: home, environment: environment)
        try Data("old".utf8).write(to: codexSkill.appendingPathComponent("SKILL.md"))

        await service.updateOutdatedSkills()
        #expect(TrailSkillInstallation.state(for: .claudeCode, home: home, environment: environment) == .installed)
        #expect(TrailSkillInstallation.state(for: .codex, home: home, environment: environment) == .outdated)

        // No skills, no install.
        try manager.removeItem(at: claudeSkill.deletingLastPathComponent())
        await service.updateOutdatedSkills()
        #expect(TrailSkillInstallation.state(for: .claudeCode, home: home, environment: environment) == .notInstalled)
    }

    @Test("Device frame repair updates busy set, triggers completion and surfaces errors")
    @MainActor
    func deviceFrameRepairLifecycle() async throws {
        let repairService = FakeDeviceFrameRepairService()
        let controller = DesktopSettingsController(
            launchAtLoginService: FakeLaunchAtLoginService(currentStatus: .disabled),
            simulatorProfileService: nil,
            frameRepairService: repairService,
            agentService: FakeAgentIntegrationService()
        )

        var completedCount = 0
        controller.repairDeviceFrames(["avd-1", "avd-2"]) {
            completedCount += 1
        }
        try await waitUntil { completedCount == 1 }
        #expect(repairService.repairedIDs == ["avd-1", "avd-2"])
        #expect(controller.repairedFrameDeviceIDs == ["avd-1", "avd-2"])
        #expect(controller.repairingFrameDeviceIDs.isEmpty)
        #expect(controller.frameRepairError == nil)

        repairService.shouldFail = true
        controller.repairDeviceFrames(["avd-3"]) {
            completedCount += 1
        }
        try await waitUntil { completedCount == 2 }
        #expect(controller.frameRepairError?.key == "settings.platforms.android.frame_repair_error")
    }

    @Test("A cancelled frame repair leaves no device stuck as repairing")
    @MainActor
    func cancelledFrameRepairClearsEveryId() async throws {
        let repairService = FakeDeviceFrameRepairService()
        repairService.shouldCancel = true
        let controller = DesktopSettingsController(
            launchAtLoginService: FakeLaunchAtLoginService(currentStatus: .disabled),
            simulatorProfileService: nil,
            frameRepairService: repairService,
            agentService: FakeAgentIntegrationService()
        )

        controller.repairDeviceFrames(["avd-1", "avd-2", "avd-3"]) {}
        try await waitUntil { controller.repairingFrameDeviceIDs.isEmpty }
        #expect(controller.repairedFrameDeviceIDs.isEmpty)
    }

    @Test("DesktopDisplayPath strips Xcode Contents/Developer and shortens home to ~")
    func displayPathFormatting() {
        let xcode = DesktopDisplayPath.format(
            "/Applications/Xcode-27.2.0-release.candidate.app/Contents/Developer",
            homePath: "/Users/dev"
        )
        #expect(xcode.display == "/Applications/Xcode-27.2.0-release.candidate.app")
        #expect(xcode.revealURL.path == "/Applications/Xcode-27.2.0-release.candidate.app")

        let android = DesktopDisplayPath.format(
            "/Users/dev/Library/Android/sdk/",
            homePath: "/Users/dev"
        )
        #expect(android.display == "~/Library/Android/sdk")
        #expect(android.revealURL.path == "/Users/dev/Library/Android/sdk")
    }

    @Test("Settings tabs and quit policies use localized catalog keys")
    func settingsKeysAreLocalized() {
        #expect(DesktopSettingsTab.allCases.map(\.localizedTitle.key) == [
            "settings.tab.general",
            "settings.tab.platforms",
            "settings.tab.agents",
            "settings.tab.remote",
        ])
        #expect(TrailQuitDevicesPolicy.allCases.map(\.localizedTitle.key) == [
            "settings.general.quit.ask",
            "settings.general.quit.shut_down",
            "settings.general.quit.keep_running",
        ])
    }
}

@MainActor
private func waitUntil(
    timeout: Duration = .seconds(2),
    condition: @MainActor () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now >= deadline {
            Issue.record("Condition did not become true within \(timeout)")
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

private final class FakeLaunchAtLoginService: DesktopLaunchAtLoginServicing, @unchecked Sendable {
    var currentStatus: DesktopLaunchAtLoginStatus
    var shouldFail = false
    var openedLoginItemsCount = 0

    init(currentStatus: DesktopLaunchAtLoginStatus) {
        self.currentStatus = currentStatus
    }

    func status() -> DesktopLaunchAtLoginStatus { currentStatus }

    func setEnabled(_ enabled: Bool) throws {
        if shouldFail { throw NSError(domain: "SettingsTests", code: 1) }
        currentStatus = enabled ? .enabled : .disabled
    }

    @MainActor
    func openLoginItemsSettings() {
        openedLoginItemsCount += 1
    }
}

private final class FakeGlobalSimulatorProfileService: DesktopGlobalSimulatorProfileServicing, @unchecked Sendable {
    var slimEnabled: Bool
    var shouldFail = false

    init(slimEnabled: Bool) {
        self.slimEnabled = slimEnabled
    }

    func globalSimulatorProfile() async throws -> TrailSimulatorProfile {
        if shouldFail { throw NSError(domain: "SettingsTests", code: 2) }
        return TrailSimulatorProfile(
            slimEnabled: slimEnabled,
            deviceID: nil,
            settings: nil,
            state: nil,
            notices: []
        )
    }

    func setGlobalSimulatorSlim(enabled: Bool) async throws -> TrailSimulatorProfile {
        if shouldFail { throw NSError(domain: "SettingsTests", code: 3) }
        slimEnabled = enabled
        return TrailSimulatorProfile(
            slimEnabled: slimEnabled,
            deviceID: nil,
            settings: nil,
            state: nil,
            notices: []
        )
    }
}

private final class FakeDeviceFrameRepairService: DesktopDeviceFrameRepairServicing, @unchecked Sendable {
    var repairedIDs: [String] = []
    var shouldFail = false
    var shouldCancel = false

    func repairDeviceFrame(deviceID: String) async throws -> DeviceShellFrameRepairReport {
        if shouldCancel { throw CancellationError() }
        if shouldFail { throw NSError(domain: "SettingsTests", code: 4) }
        repairedIDs.append(deviceID)
        return DeviceShellFrameRepairReport(
            diagnosis: DeviceShellFrameDiagnosis(deviceID: deviceID, state: .available),
            applied: true,
            backupPath: "/tmp/config.ini.backup",
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "test")
        )
    }
}

/// Claude Code's user configuration in its own temporary home, and the service that reads it. The agent CLI must not run.
private struct ConfiguredClaudeCode {
    let home: URL
    let original: Data
    let service: TrailDesktopAgentIntegrationService

    init(_ json: String) throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        original = Data(json.utf8)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try original.write(to: home.appendingPathComponent(".claude.json"))
        service = TrailDesktopAgentIntegrationService(
            home: home, environment: [:], trailExecutablePath: home.appendingPathComponent("Trail.app/Contents/MacOS/trail").path,
            runner: { _, _ in
                Issue.record("The agent CLI must not be invoked")
                return (1, "")
            }
        )
    }

    func configuration() throws -> Data { try Data(contentsOf: home.appendingPathComponent(".claude.json")) }
    func remove() { try? FileManager.default.removeItem(at: home) }
}

private final class FakeAgentIntegrationService: DesktopAgentIntegrationServicing, @unchecked Sendable {
    let trailExecutablePath = "/Applications/Trail.app/Contents/MacOS/trail"
    private let lock = NSLock()
    private var state: [DesktopAgentKind: DesktopAgentIntegrationSnapshot] = [
        .claudeCode: DesktopAgentIntegrationSnapshot(agent: .claudeCode, mcpState: .notRegistered, skillState: .notInstalled),
        .codex: DesktopAgentIntegrationSnapshot(agent: .codex, mcpState: .notRegistered, skillState: .notInstalled),
    ]
    private var continuation: AsyncStream<Void>.Continuation?
    private var recorded: [String] = []

    /// What the controller asked of the service, in order.
    var events: [String] { lock.withLock { recorded } }

    func ensureCommandLink() async {
        lock.withLock { recorded.append("ensureCommandLink") }
    }

    func snapshots() -> [DesktopAgentIntegrationSnapshot] {
        lock.withLock {
            DesktopAgentKind.allCases.compactMap { state[$0] }
        }
    }

    func setSnapshot(_ snapshot: DesktopAgentIntegrationSnapshot) {
        lock.withLock {
            state[snapshot.agent] = snapshot
        }
    }

    func emitChange() {
        lock.withLock { continuation }?.yield(())
    }

    func connect(_ agent: DesktopAgentKind, replacingAnotherTrail: Bool) async throws -> DesktopAgentIntegrationSnapshot {
        lock.withLock { recorded.append(replacingAnotherTrail ? "repoint \(agent.rawValue)" : "connect \(agent.rawValue)") }
        let updated = DesktopAgentIntegrationSnapshot(agent: agent, mcpState: .registered, skillState: .installed)
        setSnapshot(updated)
        return updated
    }

    func disconnect(_ agent: DesktopAgentKind) async throws -> DesktopAgentIntegrationSnapshot {
        lock.withLock { recorded.append("disconnect \(agent.rawValue)") }
        let updated = DesktopAgentIntegrationSnapshot(agent: agent, mcpState: .notRegistered, skillState: .notInstalled)
        setSnapshot(updated)
        return updated
    }

    func updateSkill(_ agent: DesktopAgentKind) async throws -> DesktopAgentIntegrationSnapshot {
        let updated = lock.withLock {
            let current = state[agent] ?? DesktopAgentIntegrationSnapshot(agent: agent, mcpState: .notRegistered, skillState: .notInstalled)
            let next = DesktopAgentIntegrationSnapshot(agent: agent, mcpState: current.mcpState, skillState: .installed)
            state[agent] = next
            return next
        }
        return updated
    }

    func replaceSkill(_ agent: DesktopAgentKind) async throws -> DesktopAgentIntegrationSnapshot {
        lock.withLock { recorded.append("replaceSkill \(agent.rawValue)") }
        return try await updateSkill(agent)
    }

    func updateOutdatedSkills() async {
        lock.withLock { recorded.append("updateOutdatedSkills") }
    }

    func observeChanges() -> AsyncStream<Void> {
        AsyncStream { continuation in
            self.lock.withLock {
                self.continuation = continuation
            }
        }
    }
}

private final class FakePhysicalPreferencesService: DesktopPhysicalDevicePreferencesServicing, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<DesktopPhysicalDevicePreferences, any Error>.Continuation?
    private var current = DesktopPhysicalDevicePreferences(turnOnWirelessWhenPlugged: false)
    private(set) var setValues: [Bool] = []
    var shouldFail = false
    /// When set, a change waits here until `release(_:)`: the test decides the order of the answers.
    var holdsChanges = false
    private var held: [Bool: [CheckedContinuation<Void, Never>]] = [:]
    private var heldRequests = 0

    var requestCount: Int { lock.withLock { heldRequests } }

    func release(_ value: Bool) {
        let waiting = lock.withLock { held.removeValue(forKey: value) ?? [] }
        waiting.forEach { $0.resume() }
    }

    func push(_ value: Bool) {
        lock.lock()
        current = DesktopPhysicalDevicePreferences(turnOnWirelessWhenPlugged: value)
        let continuation = continuation
        lock.unlock()
        continuation?.yield(DesktopPhysicalDevicePreferences(turnOnWirelessWhenPlugged: value))
    }

    func physicalDevicePreferences() async throws -> DesktopPhysicalDevicePreferences { current }

    func setPhysicalDevicePreferences(
        _ preferences: DesktopPhysicalDevicePreferences
    ) async throws -> DesktopPhysicalDevicePreferences {
        if shouldFail { throw NSError(domain: "SettingsTests", code: 5) }
        if holdsChanges {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    held[preferences.turnOnWirelessWhenPlugged, default: []].append(continuation)
                    heldRequests += 1
                }
            }
        }
        lock.withLock {
            setValues.append(preferences.turnOnWirelessWhenPlugged)
            current = preferences
        }
        return preferences
    }

    func observePhysicalDevicePreferences() async
        -> AsyncThrowingStream<DesktopPhysicalDevicePreferences, any Error> {
        let (stream, continuation) = AsyncThrowingStream<DesktopPhysicalDevicePreferences, any Error>
            .makeStream()
        let snapshot = lock.withLock {
            self.continuation = continuation
            return current
        }
        continuation.yield(snapshot)
        return stream
    }
}

private final class FakeQuitSettingsService: DesktopQuitSettingsServicing, @unchecked Sendable {
    struct Change {
        let keepInMenuBar: Bool?
        let devicesOnQuit: TrailQuitDevicesPolicy?
    }

    var shouldFail = false
    private(set) var changes: [Change] = []
    private var settings = TrailQuitSettings.default
    private let stream: AsyncThrowingStream<DesktopObserved<TrailQuitSettings>, any Error>
    private let continuation: AsyncThrowingStream<DesktopObserved<TrailQuitSettings>, any Error>.Continuation

    init() {
        (stream, continuation) = AsyncThrowingStream.makeStream()
    }

    func push(_ settings: TrailQuitSettings) {
        self.settings = settings
        continuation.yield(.value(settings))
    }

    func observeQuitSettings() async -> AsyncThrowingStream<DesktopObserved<TrailQuitSettings>, any Error> {
        stream
    }

    func changeQuitSettings(
        keepInMenuBar: Bool?,
        devicesOnQuit: TrailQuitDevicesPolicy?
    ) async throws -> TrailQuitSettings {
        changes.append(Change(keepInMenuBar: keepInMenuBar, devicesOnQuit: devicesOnQuit))
        if shouldFail { throw NSError(domain: "SettingsTests", code: 4) }
        if let keepInMenuBar { settings.keepInMenuBar = keepInMenuBar }
        if let devicesOnQuit { settings.devicesOnQuit = devicesOnQuit }
        return settings
    }
}

private final class FakeToolsetsService: DesktopToolsetsServicing, @unchecked Sendable {
    var shouldFail = false
    private(set) var changes: [Set<TrailToolset>] = []
    private let stream: AsyncThrowingStream<DesktopObserved<TrailToolsetSettings>, any Error>
    private let continuation: AsyncThrowingStream<DesktopObserved<TrailToolsetSettings>, any Error>.Continuation

    init() {
        (stream, continuation) = AsyncThrowingStream.makeStream()
    }

    func push(_ enabled: Set<TrailToolset>) {
        continuation.yield(.value(TrailToolsetSettings(enabled: enabled)))
    }

    func observeToolsets() async -> AsyncThrowingStream<DesktopObserved<TrailToolsetSettings>, any Error> {
        stream
    }

    func changeToolsets(_ enabled: Set<TrailToolset>) async throws -> TrailToolsetSettings {
        changes.append(enabled)
        if shouldFail { throw NSError(domain: "SettingsTests", code: 5) }
        return TrailToolsetSettings(enabled: enabled)
    }
}
