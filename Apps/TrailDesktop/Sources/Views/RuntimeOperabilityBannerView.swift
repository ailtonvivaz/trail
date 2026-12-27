import SwiftUI
import TrailMirror

struct RuntimeOperabilityBannerView: View {
    let controller: DesktopRuntimeOperabilityController
    let perform: (DesktopRuntimeRecoveryAction) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Label {
                Text("runtime.banner.title")
                    .font(.headline)
            } icon: {
                Image(symbol: "trail.warning")
                    .foregroundStyle(.orange)
            }

            Spacer(minLength: 12)

            Button {
                perform(recoveryAction)
            } label: {
                Text(recoveryAction.localizedTitle)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(radius: 6, y: 2)
    }

    private var recoveryAction: DesktopRuntimeRecoveryAction {
        switch controller.phase {
        case .failed, .retrying: .retryBootstrap
        case .idle, .probing, .ready: .reprobe
        }
    }
}
