import SwiftUI
import TrailMirror

/// One coding agent in a grouped `Form`: its mark, its name, the repair actions that apply, and a
/// `PendingSwitch` that connects or disconnects it. Settings › Agents and the onboarding's Agents
/// page show this same row; the toggle goes through `DesktopSettingsController.toggleAgent`.
struct AgentClientRow: View {
    let settings: DesktopSettingsController
    let snapshot: DesktopAgentIntegrationSnapshot
    @State private var confirmsReplacingSkill = false

    var body: some View {
        let kind = snapshot.agent
        let pending = settings.pendingAgentToggles[kind]
        let isBusy = settings.busyAgentActions.contains(kind)
        let effectiveOn = pending ?? snapshot.isConnected

        SettingsRow(verbatimTitle: kind.displayName, subtitle: subtitle) {
            Image(kind.symbolName)
                .font(.system(size: 16))
                .foregroundStyle(effectiveOn ? .primary : .secondary)
        } trailing: {
            HStack(spacing: 10) {
                if isBusy {
                    ProgressView().controlSize(.small)
                } else if pending == nil, snapshot.mcpState != .customized {
                    if snapshot.registeredElsewherePath != nil {
                        Button("settings.agents.use_this_trail") { settings.repointMCP(for: kind) }
                    } else if snapshot.needsSkillUpdate {
                        Button("settings.agents.update_skill") { settings.updateSkill(for: kind) }
                    } else if snapshot.foreignSkillReason != nil {
                        Button("settings.agents.replace_skill") { confirmsReplacingSkill = true }
                    }
                }
                PendingSwitch(
                    isOn: snapshot.isConnected,
                    pending: pending,
                    disabled: isBusy || snapshot.mcpState == .customized,
                    accessibilityLabel: kind.displayName
                ) { settings.toggleAgent(kind, to: $0) }
            }
        }
        .confirmationDialog(
            Text("settings.agents.replace_skill_title"),
            isPresented: $confirmsReplacingSkill
        ) {
            Button("settings.agents.replace_skill", role: .destructive) { settings.replaceSkill(for: kind) }
        } message: {
            Text("settings.agents.replace_skill_message")
        }
    }

    private var subtitle: LocalizedStringResource? {
        if snapshot.mcpState == .customized {
            return "settings.agents.custom_registration"
        }
        if snapshot.registeredElsewherePath != nil {
            return "settings.agents.registered_elsewhere"
        }
        if snapshot.unreadableReason != nil {
            return "settings.agents.config_unreadable"
        }
        if snapshot.foreignSkillReason != nil {
            return "settings.agents.foreign_skill"
        }
        return nil
    }
}

/// The last agent or command-link action that failed, with a way to dismiss it: shown under the
/// clients in Settings and in the onboarding alike (a failure is never silent).
struct AgentActionErrorRow: View {
    let settings: DesktopSettingsController

    var body: some View {
        if let error = settings.agentActionError, !error.isEmpty {
            HStack(alignment: .top, spacing: 8) {
                Image(symbol: "trail.warning-fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(verbatim: error)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("settings.action.dismiss") { settings.clearAgentError() }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }
        }
    }
}
