import SwiftUI
import TrailClient
import TrailMirror

/// The recents: pinned first, then newest first (the controller's order). The whole row picks; a second click
/// lets go. The picked recent opens its actions in its own row. Pin and remove: context menu, pin also by swipe.
struct LocationRecentsSection: View {
    let controller: LocationController
    let onTeleport: (LocationPlace) -> Void
    let onGo: (LocationPlace, LocationTravelMode?) -> Void

    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Section {
            ForEach(controller.recents) { saved in
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) {
                            if isSelected(saved) { controller.select(nil) } else { controller.select(saved) }
                        }
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            LocationPlaceRow(saved: saved, icon: saved.pinned ? "pin.fill" : "clock")
                            Spacer(minLength: 0)
                            if let distance = distanceText(to: saved) {
                                Text(verbatim: distance)
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                            }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help(Text(verbatim: saved.name))
                    if isSelected(saved) {
                        LocationPlaceActions(
                            mode: controller.mode,
                            onTeleport: { onTeleport(saved.place) },
                            onGo: { onGo(saved.place, $0) }
                        )
                        .transition(.opacity)
                    }
                }
                .contextMenu {
                    pinButton(saved)
                    Button("location.recents.remove", systemImage: "trash", role: .destructive) {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { controller.remove(saved) }
                    }
                }
                .swipeActions(edge: .leading) { pinButton(saved) }
            }
        } header: {
            Text("location.recents")
        } footer: {
            if controller.recents.isEmpty, controller.selected == nil {
                Text("location.empty_hint")
            }
        }
    }

    @ViewBuilder
    private func pinButton(_ saved: SavedLocationPlace) -> some View {
        if saved.pinned {
            Button("location.recents.unpin", systemImage: "pin.slash") { controller.unpin(saved) }
        } else {
            Button("location.recents.pin", systemImage: "pin") { controller.pin(saved) }
        }
    }

    private func isSelected(_ saved: SavedLocationPlace) -> Bool {
        controller.selected?.coordinates == saved.coordinates
    }

    /// How far a place is from where the device is simulated now; nothing without a position or when it is here.
    private func distanceText(to saved: SavedLocationPlace) -> String? {
        guard let meters = controller.distanceMeters(to: saved.coordinates), meters >= 50 else { return nil }
        return Measurement(value: meters, unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .road).locale(locale))
    }
}

struct LocationPlaceRow: View {
    let name: String
    let detail: String?
    let coordinates: LocationCoordinates
    let icon: String
    /// A row in a list keeps one line; the picked place shows its whole name.
    var nameLines = 1

    init(place: LocationPlace, icon: String, nameLines: Int = 1) {
        name = place.name
        detail = place.detail
        coordinates = place.coordinates
        self.icon = icon
        self.nameLines = nameLines
    }

    init(saved: SavedLocationPlace, icon: String, nameLines: Int = 1) {
        name = saved.name
        detail = saved.detail
        coordinates = saved.coordinates
        self.icon = icon
        self.nameLines = nameLines
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(symbol: icon)
                .foregroundStyle(.secondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                    .lineLimit(nameLines)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: detail ?? LocationStateStrip.coordinateText(coordinates))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(nameLines)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .contentShape(.rect)
    }
}
