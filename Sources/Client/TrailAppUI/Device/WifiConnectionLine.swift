import SwiftUI

/// A quiet line above Use: whether Wi-Fi is on, with an action when it is off. The same words on iOS and Android; the
/// tooltip names what each system turns on. While it runs the button is a small progress in its
/// place (the line keeps its height); a failure turns the text into the short reason, the button stays.
public struct WifiConnectionLine: View {
    let line: WifiConnectionButtonPolicy.Line
    let controller: DeviceWifiConnectionController
    let isAndroid: Bool

    public init(line: WifiConnectionButtonPolicy.Line, controller: DeviceWifiConnectionController, isAndroid: Bool) {
        self.line = line
        self.controller = controller
        self.isAndroid = isAndroid
    }

    public var body: some View {
        // The next state pushes the line out from below, clipped to the line itself: nothing slides
        // sideways as the text gets shorter and no icon competes with Use. The spinner shows at once: waiting
        // to show it read as a delay.
        ZStack {
            switch line {
            case .offer:
                // Side by side where the card is wide enough (the Desktop), the action under the
                // words in a narrow one (an iPhone's card): never wrapped around the button.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) {
                        offerMessage.fixedSize()
                        offerAction
                    }
                    VStack(spacing: 4) {
                        offerMessage.multilineTextAlignment(.center)
                        offerAction
                    }
                }
                .transition(.push(from: .bottom))
            case .on:
                Text("surface.use.wifi_on")
                    .foregroundStyle(.secondary)
                    .transition(.push(from: .bottom))
            }
        }
        .frame(maxWidth: .infinity)
        .clipped()
        .font(.callout)
        .controlSize(.small)
        .animation(.smooth(duration: 0.35), value: line)
        .animation(.smooth(duration: 0.3), value: controller.phase)
    }

    private var offerMessage: some View {
        Group {
            if controller.offersADBRestart {
                Text("surface.use.wifi_adb_local_network")
            } else if case let .failed(guidance) = controller.phase {
                Text(guidance.message)
            } else {
                Text("surface.use.wifi_off")
            }
        }
        .foregroundStyle(.secondary)
    }

    private var offerAction: some View {
        ZStack {
            Group {
                if controller.offersADBRestart {
                    Button("wifi.connection.restart_adb", action: controller.restartADBAndTurnOn)
                        .help(Text("wifi.connection.adb_restart_warning"))
                } else {
                    Button("surface.use.wifi_turn_on", action: controller.turnOn)
                        .help(isAndroid
                            ? Text("surface.use.wifi_turn_on.help.android")
                            : Text("surface.use.wifi_turn_on.help.ios"))
                }
            }
            .buttonStyle(.borderless)
            .tint(.accentColor)
            .opacity(controller.isWorking ? 0 : 1)
            .disabled(controller.isWorking)
            if controller.isWorking {
                ProgressView()
                    .controlSize(.small)
                    .transition(.opacity)
            }
        }
    }
}
