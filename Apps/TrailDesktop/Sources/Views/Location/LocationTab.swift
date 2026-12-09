import CoreLocation
import MapKit
import SwiftUI
import TrailClient
import TrailLogging

/// The Location tab: state strip on top, the map (min 230, max 380) with the search and the picked place floating
/// on it, the recents below. Everything shown comes from `LocationController`; the view only sends actions.
struct LocationTab: View {
    let controller: LocationController
    /// A physical iPhone keeps a simulated location after Trail lets go, until it is restored.
    var isPhysicalIPhone = false
    /// The device's current diagnostic code (such as `ios_device_location_simulation_active`).
    var deviceDiagnosticCode: String? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var ride = LocationRide()
    /// Height of what floats on the map (search + picked card): the uncovered area is the rest.
    @State private var floatingHeight: CGFloat = 0

    var body: some View {
        content
            .errorAlert(
                "location.error.title",
                error: controller.presentedError,
                dismissTitle: "action.dismiss",
                onDismiss: controller.dismissError
            )
    }

    @ViewBuilder
    private var content: some View {
        switch controller.presentationState {
        case .inactive, .loading:
            ContentUnavailableView {
                Label("location.loading", systemImage: "location.circle")
            } actions: {
                ProgressView().controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .failed(error):
            ContentUnavailableView {
                Label("location.failed", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error.localizationKey)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready:
            mapFirstBody
        }
    }

    // MARK: Layout

    private var mapFirstBody: some View {
        VStack(spacing: 0) {
            LocationStateStrip(controller: controller)
            if isPhysicalIPhone, deviceDiagnosticCode == "ios_device_location_simulation_active" {
                Label("location.physical.restore_pending", systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .help(Text(verbatim: "ios_device_location_simulation_active"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
            Divider()
            map
                // Capped: past this the extra height goes to the list below, not to more map.
                .frame(minHeight: 230, maxHeight: 380)
                .overlay(alignment: .top) {
                    VStack(spacing: 8) {
                        searchField
                        if let place = pickedOutsideRecents {
                            LocationPickedCard(
                                place: place,
                                mode: controller.mode,
                                onClose: { animate { controller.select(nil) } },
                                onTeleport: { teleport(place) },
                                onGo: { go(place, mode: $0) }
                            )
                            .glassEffect(.regular, in: .rect(cornerRadius: 14))
                            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                        }
                    }
                    .padding(10)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        floatingHeight = height
                        // The uncovered area changed (card in/out): keep the picked place in its middle.
                        if let selected = controller.selected, !isRiding { ride.refit(selected.coordinates.mapCoordinate) }
                    }
                }
            Form {
                LocationRecentsSection(
                    controller: controller,
                    onTeleport: { teleport($0) },
                    onGo: { go($0, mode: $1) }
                )
            }
            .formStyle(.grouped)
            .scrollBounceBehavior(.basedOnSize)
            // Content height when there is room; in a short window the list scrolls and the map keeps its controls.
            .frame(minHeight: 120, idealHeight: lowerHeight, maxHeight: .infinity)
        }
        // Esc lets go of the picked place, wherever it shows.
        .background {
            if controller.selected != nil {
                Button("location.picked.close") { animate { controller.select(nil) } }
                    .keyboardShortcut(.cancelAction)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }
        .onChange(of: controller.trip, initial: true) { syncRide() }
        .onChange(of: controller.tripReceivedAt) { syncRide() }
        .onChange(of: controller.tripPath?.pathRevision) { syncRide() }
        .onChange(of: controller.isTripActive) { _, active in
            // Back to a flat map on the point where the trip ended or never started.
            if !active, let resting = controller.restingCoordinate { ride.fit([resting.mapCoordinate]) }
        }
        .onChange(of: controller.selected) { _, selected in
            if let selected, !isRiding { ride.refit(selected.coordinates.mapCoordinate) }
        }
    }

    private var map: some View {
        LocationRideMap(
            ride: ride,
            resting: controller.restingCoordinate?.mapCoordinate,
            onTrip: controller.isTripActive,
            pin: (controller.selected ?? controller.destination).map { ($0.name, $0.coordinates.mapCoordinate) },
            topInset: floatingHeight,
            onOverview: {
                animate { if ride.following { ride.showRemaining() } else { ride.follow() } }
            },
            onPick: { pickMapPoint($0) }
        )
    }

    private var searchField: some View {
        LocationSearchField(
            prompt: "location.search.prompt",
            near: controller.restingCoordinate?.mapCoordinate,
            onPick: { place in animate { controller.select(place) } },
            onCoordinates: { text in animate { _ = controller.selectCoordinates(pairText: text) } }
        )
    }

    /// Picked from the search or the map; a recent opens its actions in its own row.
    private var pickedOutsideRecents: LocationPlace? {
        guard let selected = controller.selected,
              !controller.recents.contains(where: { $0.coordinates == selected.coordinates }) else { return nil }
        return selected
    }

    /// The form under the map keeps its content height; the map takes the rest.
    private var lowerHeight: CGFloat {
        let rows = CGFloat(min(controller.recents.count, 5))
        let picked: CGFloat = controller.selected != nil && pickedOutsideRecents == nil ? 40 : 0
        return 48 + rows * 52 + picked
    }

    /// The camera rides with a trip: a picked place does not take it away.
    private var isRiding: Bool { controller.isTripActive && ride.following }

    // MARK: Actions

    private func animate(_ change: () -> Void) {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.3), change)
    }

    private func syncRide() {
        let road = controller.roadPoints.map(\.mapCoordinate)
        ride.sync(
            status: controller.trip,
            receivedAt: controller.tripReceivedAt ?? CACurrentMediaTime(),
            road: road
        )
    }

    /// Mid-trip, Teleport ends the trip and jumps there.
    private func teleport(_ place: LocationPlace) {
        animate {
            controller.teleport(place)
            controller.select(nil)
        }
        ride.fit([place.coordinates.mapCoordinate])
    }

    private func go(_ place: LocationPlace, mode: LocationTravelMode?) {
        animate {
            controller.startTrip(to: place, mode: mode)
            controller.select(nil)
        }
    }

    /// A point clicked on the map: named with its coordinates (the daemon keeps no localized text), then its
    /// address as soon as MapKit answers.
    private func pickMapPoint(_ coordinate: CLLocationCoordinate2D) {
        let place: LocationPlace
        do {
            let valid = try DesktopLocationCoordinate(latitude: coordinate.latitude, longitude: coordinate.longitude)
            place = try LocationPlace(
                name: "\(valid.latitudeText), \(valid.longitudeText)",
                coordinates: LocationCoordinates(latitude: valid.latitude, longitude: valid.longitude)
            )
        } catch {
            DesktopLog.application.error("Location map point rejected code=\(error: error)")
            return
        }
        animate { controller.select(place) }
        Task { await describe(place) }
    }

    private func describe(_ place: LocationPlace) async {
        let location = CLLocation(latitude: place.coordinates.latitude, longitude: place.coordinates.longitude)
        guard let request = MKReverseGeocodingRequest(location: location) else {
            DesktopLog.application.debug("Location reverse geocoding request unavailable")
            return
        }
        let item: MKMapItem?
        do {
            item = try await request.mapItems.first
        } catch {
            DesktopLog.application.debug("Location reverse geocoding failed code=\(error: error)")
            return
        }
        guard let address = item?.address?.shortAddress ?? item?.name,
              controller.selected == place else { return }
        let described = LocationPlace(name: place.name, detail: address, coordinates: place.coordinates)
        animate { controller.select(described) }
    }
}
