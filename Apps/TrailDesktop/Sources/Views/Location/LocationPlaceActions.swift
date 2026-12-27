import CoreLocation
import SwiftUI
import TrailClient
import TrailMirror

extension LocationCoordinates {
    var mapCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

/// Two equal halves: Teleport, or travel there. "Go by <mode>" is a split button: the click goes with the
/// current mode, the arrow picks another.
struct LocationPlaceActions: View {
    let mode: LocationTravelMode
    let onTeleport: () -> Void
    /// nil = the main click (the current mode); a mode = picked from the arrow menu.
    let onGo: (LocationTravelMode?) -> Void

    @State private var width: CGFloat = 0

    var body: some View {
        // Exact halves: a split button sizes to its title and ignores a flexible frame, so both get a measured width.
        Color.clear
            .frame(height: 24)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .overlay(alignment: .leading) {
                let half = max((width - 8) / 2, 0)
                HStack(spacing: 8) {
                    Button(action: onTeleport) {
                        Label("location.action.teleport", symbol: "trail.focus").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(width: half)
                    LocationTravelMenuButton(mode: mode, onGo: onGo)
                        .frame(width: half)
                        // Always on: the daemon starts from the device's position and says so when it has none.
                        .help(Text("location.action.go.help"))
                }
            }
    }
}

/// The picked place outside the list: name (whole, two lines if it needs), a way out, the two actions.
struct LocationPickedCard: View {
    let place: LocationPlace
    let mode: LocationTravelMode
    let onClose: () -> Void
    let onTeleport: () -> Void
    let onGo: (LocationTravelMode?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                LocationPlaceRow(place: place, icon: "trail.location", nameLines: 2)
                Spacer(minLength: 0)
                Button("location.picked.close", systemImage: "xmark", action: onClose)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("location.picked.close")
            }
            LocationPlaceActions(mode: mode, onTeleport: onTeleport, onGo: onGo)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}
