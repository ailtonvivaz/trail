import AppKit
import SwiftUI
import TrailClient
import TrailInstallation

/// Settings › Agents: connect/disconnect Trail MCP + Skill in Claude Code and Codex using a
/// trailing `PendingSwitch`, plus "Other Client…" for manual stdio/JSON configuration.
struct AgentsSettingsPane: View {
    let settings: DesktopSettingsController

    @State private var showManualSheet = false

    var body: some View {
        SettingsPage {
            AgentsTerminalSection(settings: settings)
            Section {
                ForEach(settings.agentSnapshots) { snapshot in
                    AgentClientRow(settings: settings, snapshot: snapshot)
                }
                AgentActionErrorRow(settings: settings)
            } header: {
                SettingsSectionHeader(
                    actionTitle: "settings.agents.other_client",
                    action: { showManualSheet = true }
                ) {
                    Text("settings.agents.clients_section")
                }
            } footer: {
                Text("settings.agents.clients_footer")
                    .fixedSize(horizontal: false, vertical: true)
            }
            toolsetsSection
        }
        .sheet(isPresented: $showManualSheet) {
            ManualMCPSettingsSheet(configuration: settings.manualMCPConfiguration)
        }
    }

    // MARK: Toolsets

    /// Same pattern as Language & Region: nothing reaches the agents until Apply.
    private var toolsetsSection: some View {
        let toolsets = settings.toolsets
        return Section {
            ForEach(TrailToolset.allCases, id: \.self) { toolset in
                Toggle(isOn: Binding(
                    get: { toolsets.draft.contains(toolset) },
                    set: { toolsets.set(toolset, enabled: $0) }
                )) {
                    PendingChangeRowLabel(title: toolset.localizedTitle, pending: toolsets.isPending(toolset))
                    Text(toolset.localizedSummary)
                }
                .disabled(toolset == .basic || !toolsets.hasLoaded)
            }
        } header: {
            PendingChangeSectionHeader(
                title: "settings.agents.toolsets_section",
                phase: toolsets.pendingChangePhase,
                hasPending: toolsets.hasPending,
                discard: toolsets.discard,
                apply: toolsets.apply
            )
        } footer: {
            Text("settings.agents.toolsets_footer")
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension TrailToolset {
    var localizedTitle: LocalizedStringResource {
        switch self {
        case .basic: "settings.agents.toolset.basic"
        case .device: "settings.agents.toolset.device"
        case .inspector: "settings.agents.toolset.inspector"
        case .screenReader: "settings.agents.toolset.screen_reader"
        case .locationCamera: "settings.agents.toolset.location_camera"
        case .network: "settings.agents.toolset.network"
        case .logs: "settings.agents.toolset.logs"
        case .capture: "settings.agents.toolset.capture"
        case .advanced: "settings.agents.toolset.advanced"
        }
    }

    var localizedSummary: LocalizedStringResource {
        switch self {
        case .basic: "settings.agents.toolset.basic.summary"
        case .device: "settings.agents.toolset.device.summary"
        case .inspector: "settings.agents.toolset.inspector.summary"
        case .screenReader: "settings.agents.toolset.screen_reader.summary"
        case .locationCamera: "settings.agents.toolset.location_camera.summary"
        case .network: "settings.agents.toolset.network.summary"
        case .logs: "settings.agents.toolset.logs.summary"
        case .capture: "settings.agents.toolset.capture.summary"
        case .advanced: "settings.agents.toolset.advanced.summary"
        }
    }
}

extension ToolsetsSettingsController {
    var pendingChangePhase: PendingChangePhase {
        switch phase {
        case .idle: .idle
        case .applying: .applying("info.regional.applying")
        case .applied: .applied
        case .failed: .failed
        }
    }
}

struct ManualMCPSettingsSheet: View {
    let configuration: DesktopManualMCPConfiguration
    @Environment(\.dismiss) private var dismiss
    @State private var copiedKind: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("settings.agents.manual.command")
                            Spacer()
                            Button(
                                copiedKind == "cmd"
                                    ? LocalizedStringResource("settings.action.copied")
                                    : "settings.action.copy"
                            ) {
                                copy(configuration.command)
                                copiedKind = "cmd"
                            }
                        }
                        Text(verbatim: configuration.command)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("settings.agents.manual.json")
                            Spacer()
                            Button(
                                copiedKind == "json"
                                    ? LocalizedStringResource("settings.action.copied")
                                    : "settings.agents.manual.copy_json"
                            ) {
                                copy(configuration.json)
                                copiedKind = "json"
                            }
                        }
                        Text(verbatim: configuration.json)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } header: {
                    Text("settings.agents.manual.title")
                        .font(.headline)
                } footer: {
                    Text("settings.agents.manual.footer")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("action.close") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 480)
        .task(id: copiedKind) {
            guard copiedKind != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            copiedKind = nil
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
