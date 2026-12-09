import AppKit
import SwiftUI
import TrailClient
import TrailInstallation

/// The Terminal section of a grouped `Form`: the `trail` command link, with its install, relink and
/// remove actions. Settings › Agents and the onboarding's Agents page show this same section.
/// Nothing shows until the daemon's `commandLink` topic has said something.
struct AgentsTerminalSection: View {
    let settings: DesktopSettingsController
    /// Replaces "Creates the link …" under the command while it is not installed (the onboarding says
    /// why the command matters instead).
    var installSubtitle: LocalizedStringResource?

    var body: some View {
        if let link = settings.commandLink {
            terminalSection(link)
        }
    }

    private var commandName: String { TrailProduct.commandName }

    private func shortened(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    @ViewBuilder
    private func terminalSection(_ link: CommandLinkState) -> some View {
        Section("settings.agents.terminal_section") {
            if let path = link.location {
                let location = shortened(path)
                let folder = shortened(URL(fileURLWithPath: path).deletingLastPathComponent().path)
                commandRow(link, location: location)
                if link.state == .pointsHere, link.channel != .homebrew, let pathHint = settings.commandLinkPathHint {
                    SettingsCommandRow(
                        icon: "exclamationmark.triangle.fill",
                        iconColor: .orange,
                        title: "settings.agents.terminal.path_title \(folder)",
                        detail: "settings.agents.terminal.path_detail \(commandName)",
                        command: pathHint
                    )
                }
            } else {
                // A development build without `TRAIL_COMMAND_LINK_DIR` never touches the real link.
                SettingsRow(
                    title: "settings.agents.terminal.title \(commandName)",
                    subtitle: "settings.agents.terminal.unavailable"
                ) {
                    Image(systemName: "terminal").foregroundStyle(.secondary)
                } trailing: {
                    EmptyView()
                }
            }
        }
    }

    @ViewBuilder
    private func commandRow(_ link: CommandLinkState, location: String) -> some View {
        let target = link.target.map(shortened) ?? ""
        let title: LocalizedStringResource = "settings.agents.terminal.title \(commandName)"
        if link.channel == .homebrew {
            // Homebrew links the command itself; Trail leaves it alone.
            SettingsRow(title: title, subtitle: "settings.agents.terminal.homebrew \(location)") {
                terminalIcon
            } trailing: {
                installedBadge
            }
        } else {
            switch link.state {
            case .absent:
                let subtitle: LocalizedStringResource = installSubtitle
                    ?? "settings.agents.terminal.install_subtitle \(location)"
                SettingsRow(title: title, subtitle: subtitle) {
                    terminalIcon
                } trailing: {
                    terminalActions {
                        Button("settings.agents.terminal.install") { settings.installCommandLink() }
                    }
                }
            case .pointsHere:
                SettingsRow(title: title, subtitle: "settings.agents.terminal.linked \(location) \(target)") {
                    terminalIcon
                } trailing: {
                    terminalActions {
                        installedBadge
                        removeMenu
                    }
                }
            case .pointsToAnotherTrail where link.targetExists == false:
                SettingsRow(title: title, subtitle: "settings.agents.terminal.broken \(location) \(target)") {
                    warningIcon
                } trailing: {
                    terminalActions {
                        Button("settings.agents.terminal.relink") { settings.installCommandLink() }
                        removeMenu
                    }
                }
            case .pointsToAnotherTrail:
                SettingsRow(title: title, subtitle: otherTrailSubtitle(link, location: location, target: target)) {
                    warningIcon
                } trailing: {
                    terminalActions {
                        Button("settings.agents.terminal.use_this") {
                            settings.installCommandLink(replacingAnotherTrail: true)
                        }
                    }
                }
            case .notTrails:
                // Something that is not Trail's sits there: Trail leaves it alone.
                SettingsRow(title: title, subtitle: "settings.agents.terminal.not_trails \(location)") {
                    warningIcon
                } trailing: {
                    EmptyView()
                }
            }
        }
    }

    private func otherTrailSubtitle(_ link: CommandLinkState, location: String, target: String) -> LocalizedStringResource {
        if let version = link.targetVersion {
            "settings.agents.terminal.other_trail \(location) \(version) \(target)"
        } else {
            "settings.agents.terminal.other_trail_unversioned \(location) \(target)"
        }
    }

    private var terminalIcon: some View {
        Image(systemName: "terminal").foregroundStyle(.secondary)
    }

    private var warningIcon: some View {
        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
    }

    private var installedBadge: some View {
        Label("settings.agents.terminal.installed", systemImage: "checkmark.circle.fill")
            .foregroundStyle(.green)
    }

    private var removeMenu: some View {
        Menu {
            Button("settings.agents.terminal.remove", role: .destructive) { settings.removeCommandLink() }
        } label: {
            Image(systemName: "ellipsis")
                .accessibilityLabel(Text("settings.agents.terminal.more"))
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private func terminalActions<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 10) {
            if settings.commandLinkBusy {
                ProgressView().controlSize(.small)
            } else {
                content()
            }
        }
    }
}
