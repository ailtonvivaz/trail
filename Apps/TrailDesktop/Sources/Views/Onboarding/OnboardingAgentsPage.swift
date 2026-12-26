import SwiftUI
import TrailInstallation
import TrailMirror

/// "Agents": Settings › Agents itself in the onboarding's frame, shown only when Trail found a coding
/// agent on this Mac. The `trail` command in Terminal, then one switch per client found (the same
/// `AgentClientRow` Settings has); turning the first on installs the command too. What a switch sets up
/// is said once under the list. Nothing here keeps a copy: it reads `DesktopSettingsController`, which
/// follows the agents' files and the command link while this window owns it.
struct OnboardingAgentsPage: View {
    let state: DesktopAppState
    @State private var showsManual = false

    private var settings: DesktopSettingsController { state.settings }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                bridge
                    .padding(.top, OnboardingPageHeader.markCenterY - OnboardingPageHeader.markSize / 2)
                    .padding(.bottom, 10)
                Text("onboarding.agents.title").obTitle()
                Text("onboarding.agents.lead").obLead().padding(.top, 4).padding(.bottom, 18)
            }
            .obEnter(0)
            list
                .frame(maxWidth: 600)
                .obEnter(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 48)
    }

    // MARK: Header

    /// The bridge's parts; the window lands its brand mark on the first one.
    static let bridgeSpacing: CGFloat = 10
    /// Six dashes of 5 with gaps of 4: starts and ends on a dash, so both gaps to the marks are equal.
    static let bridgeLine: CGFloat = 50
    /// The agent's side: as big as the visible part of the app icon next to it. The mark is the real icon
    /// (`NSApp.applicationIconImage`), which draws 824 of its 1024 pt (the macOS icon margin).
    static var agentSize: CGFloat { (OnboardingPageHeader.markSize * 824 / 1024).rounded() }
    static var bridgeWidth: CGFloat { OnboardingPageHeader.markSize + agentSize + bridgeLine + bridgeSpacing * 2 }

    /// Trail's mark (the window's, landing here) linked to a generic agent: no brand logos up here.
    /// The line turns green once a client is connected.
    private var bridge: some View {
        let on = settings.agentSnapshots.contains { $0.isDetected && $0.isConnected }
        let side = OnboardingPageHeader.markSize
        return HStack(spacing: Self.bridgeSpacing) {
            Color.clear.frame(width: side, height: side)
            Line()
                .stroke(
                    on ? AnyShapeStyle(.green) : AnyShapeStyle(.separator),
                    style: StrokeStyle(lineWidth: 2, dash: [5, 4])
                )
                .frame(width: Self.bridgeLine, height: 2)
            Image(symbol: "trail.agent")
                .font(.system(size: Self.agentSize * 0.48))
                .foregroundStyle(.primary)
                .frame(width: Self.agentSize, height: Self.agentSize)
                .background(.quaternary, in: .circle)
        }
        .accessibilityHidden(true)
        .animation(.smooth, value: on)
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path { $0.move(to: CGPoint(x: 0, y: rect.midY)); $0.addLine(to: CGPoint(x: rect.maxX, y: rect.midY)) }
        }
    }

    // MARK: List

    private var list: some View {
        Form {
            AgentsTerminalSection(settings: settings, installSubtitle: "onboarding.agents.terminal_subtitle")
            Section {
                ForEach(settings.agentSnapshots.filter(\.isDetected)) { snapshot in
                    AgentClientRow(settings: settings, snapshot: snapshot)
                }
                AgentActionErrorRow(settings: settings)
            } header: {
                SettingsSectionHeader(
                    actionTitle: "settings.agents.other_client",
                    action: { showsManual = true }
                ) {
                    Text("settings.agents.clients_section")
                }
            } footer: {
                Text("onboarding.agents.clients_footer")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .animation(.smooth(duration: 0.3), value: settings.commandLink?.state)
        .sheet(isPresented: $showsManual) {
            ManualMCPSettingsSheet(configuration: settings.manualMCPConfiguration)
        }
    }
}
