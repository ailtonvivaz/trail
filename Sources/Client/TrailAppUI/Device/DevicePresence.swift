import Foundation
import SwiftUI
import TrailClient
import TrailMirror

extension TrailClientAuthor {
    /// The kind as a technical term ("CLI", "MCP", "Trail Desktop").
    public var kindTitle: LocalizedStringResource {
        switch kind {
        case .cli: "presence.kind.cli"
        case .mcp: "presence.kind.mcp"
        case .desktop: "presence.kind.desktop"
        case .remote: "presence.kind.remote"
        case .test, .unknown, .daemon: "presence.kind.other"
        }
    }

    /// The client's own name (data), else its kind: what the pill and VoiceOver say.
    public var displayName: String { name ?? String(localized: kindTitle) }
}

/// Who is using the device, in a sentence ("Claude Code and Codex are using this device"): the
/// lead by name, the next one by name when it is the only other, else counted. A pure function so
/// it is tested without a view.
public enum DevicePresenceSentence {
    /// `drivers` lead first (`DevicePresenceController.leadFirstDrivers`); nil with none.
    public static func using(_ drivers: [DeviceDriver]) -> LocalizedStringResource? {
        guard let lead = drivers.first?.client.displayName else { return nil }
        switch drivers.count {
        case 1: return "presence.using.one \(lead)"
        case 2: return "presence.using.two \(lead) \(drivers[1].client.displayName)"
        default: return "presence.using.more \(lead) \(drivers.count - 1)"
        }
    }
}

/// Who else uses the device: a sparkles icon in the color of the client the ring shows, at the end of the Desktop's app pill or as its own pill in the canvas controls.
/// The sentence is its tooltip and its VoiceOver label; a click opens the legend. The icon
/// bounces on every touch from another client, so a touch is felt even when the finger is out of
/// sight.
public struct DevicePresenceButton: View {
    let presence: DevicePresenceController
    /// Touches from other clients; nil without a stream (nothing to bounce on).
    let touches: MirrorRemoteTouches?
    @State private var showsLegend = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(presence: DevicePresenceController, touches: MirrorRemoteTouches?) {
        self.presence = presence
        self.touches = touches
    }

    public var body: some View {
        let sentence = DevicePresenceSentence.using(presence.leadFirstDrivers)
        Button { showsLegend.toggle() } label: {
            Image(systemName: "sparkles")
                .foregroundStyle(presence.ringColor.map { Color(platform: $0) } ?? .secondary)
                .animation(.smooth(duration: 0.4), value: presence.ringColor)
                // A bounce needs a changing value; with Reduce Motion the value never changes.
                .symbolEffect(.bounce, value: reduceMotion ? 0 : touches?.receivedCount ?? 0)
        }
        // The pill's own icon style: the same inset and hover as the app menu at its start.
        .buttonStyle(ControlPillButtonStyle())
        .help(sentence.map(Text.init) ?? Text(verbatim: ""))
        .accessibilityLabel(sentence.map(Text.init) ?? Text(verbatim: ""))
        .popover(isPresented: $showsLegend, arrowEdge: .bottom) {
            DevicePresenceLegend(drivers: presence.leadFirstDrivers, appearances: presence.appearances)
        }
    }
}

/// One row per client using the device, in the sentence's order: its shape and color (the touch's
/// name tag uses the same), its name (data) or its kind when it sent none, and its kind.
struct DevicePresenceLegend: View {
    let drivers: [DeviceDriver]
    let appearances: DriverAppearanceRegistry

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("presence.legend.title").font(.headline)
            ForEach(drivers, id: \.client.instanceID) { driver in
                HStack(spacing: 8) {
                    if let appearance = appearances.appearance(for: driver.client.instanceID) {
                        PresenceShape(kind: appearance.shape)
                            .fill(Color(platform: appearance.color))
                            .frame(width: 12, height: 12)
                    }
                    if let name = driver.client.name {
                        Text(verbatim: name)
                    } else {
                        Text(driver.client.kindTitle)
                    }
                    // The kind beside a name; an unnamed client already reads as its kind.
                    if driver.client.name != nil {
                        Spacer(minLength: 12)
                        Text(driver.client.kindTitle).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(14)
        .frame(minWidth: 220)
    }
}
