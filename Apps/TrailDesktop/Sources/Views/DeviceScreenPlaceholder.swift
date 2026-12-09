import SwiftUI

/// The device screen while there is no picture yet (device off, booting, stream connecting):
/// a neutral system surface, optionally with a discreet progress indicator and state content.
struct DeviceScreenPlaceholder<Content: View>: View {
    var showsProgress = true
    @ViewBuilder var content: () -> Content

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            content()
            if showsProgress {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

extension DeviceScreenPlaceholder where Content == EmptyView {
    init(showsProgress: Bool = true) {
        self.init(showsProgress: showsProgress) { EmptyView() }
    }
}
