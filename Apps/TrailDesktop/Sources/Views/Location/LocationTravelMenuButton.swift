import SwiftUI
import TrailClient

/// SwiftUI's split pull-down (`Menu` with a primary action): the click goes with the current mode, the arrow
/// picks another. Flexible sizing makes it take the width it is given, so the two actions are true halves.
struct LocationTravelMenuButton: View {
    let mode: LocationTravelMode
    /// nil = the main click (keep the mode); a mode = picked from the arrow menu.
    let onGo: (LocationTravelMode?) -> Void

    var body: some View {
        Menu {
            ForEach(LocationTravelMode.allCases) { option in
                Button { onGo(option) } label: {
                    Label { Text(option.goTitle) } icon: { Image(systemName: option.symbolName) }
                }
            }
        } label: {
            Label { Text(mode.goTitle) } icon: { Image(systemName: mode.symbolName) }
        } primaryAction: {
            onGo(nil)
        }
        .menuStyle(.button)
        .buttonSizing(.flexible)
    }
}
