import SwiftUI

/// Discreet loading shown in place of the whole device while its shell is still resolving for
/// the first time: no rectangle, no black, only the page background and a small indicator.
public struct DeviceShellLoadingView: View {
    public init() {}

    public var body: some View {
        ProgressView()
            .controlSize(.small)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityLabel(Text("workspace.preparing"))
    }
}
