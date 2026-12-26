import CoreLocation
import MapKit
import SwiftUI
import TrailAppUI
import TrailMirror

/// The map of the Location tab. Its own view so the per-frame position and camera redraw the map, not the tab.
struct LocationRideMap: View {
    @Bindable var ride: LocationRide
    /// Where the device is with no trip running.
    let resting: CLLocationCoordinate2D?
    let onTrip: Bool
    let pin: (name: String, coordinate: CLLocationCoordinate2D)?
    /// What floats on the map is not map: framing and controls use the uncovered part.
    let topInset: CGFloat
    /// Whole remaining route ⇄ riding close (the tab animates its own state with it).
    let onOverview: () -> Void
    let onPick: (CLLocationCoordinate2D) -> Void
    @Namespace private var glass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        ride: LocationRide,
        resting: CLLocationCoordinate2D?,
        onTrip: Bool,
        pin: (name: String, coordinate: CLLocationCoordinate2D)?,
        topInset: CGFloat,
        onOverview: @escaping () -> Void,
        onPick: @escaping (CLLocationCoordinate2D) -> Void
    ) {
        self.ride = ride
        self.resting = resting
        self.onTrip = onTrip
        self.pin = pin
        self.topInset = topInset
        self.onOverview = onOverview
        self.onPick = onPick
    }

    var body: some View {
        MapReader { proxy in
            Map(position: $ride.camera) {
                if let position = onTrip ? (ride.position ?? resting) : resting {
                    Annotation("location.map.current_position", coordinate: position) {
                        LocationPositionPuck(heading: onTrip ? ride.puckHeading : nil)
                    }
                    .annotationTitles(.hidden)
                }
                if onTrip, let line = ride.line {
                    MapPolyline(line).stroke(.tint, lineWidth: 4)
                }
                if let pin {
                    Marker(coordinate: pin.coordinate) { Label(pin.name, symbol: "trail.location") }.tint(.red)
                }
            }
            // Flat while riding: 3D buildings would hide the route and the position.
            .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
            .onMapCameraChange(frequency: .continuous) { ride.observe($0.camera) }
            .safeAreaPadding(.top, topInset)
            // Our own zoom, not MapKit's stepper: the ride moves the camera itself.
            .mapControls { }
            .overlay(alignment: .bottomTrailing) { controls }
            // Global on both ends: the tap's local space is the padded view, so `.local` put the pick off by the
            // top inset (the search field and the picked place's card).
            .onTapGesture(coordinateSpace: .global) { point in
                guard let coordinate = proxy.convert(point, from: .global) else { return }
                onPick(coordinate)
            }
            .background {
                LocationFrameTicker(active: onTrip) { ride.frame(at: $0) } onInput: { ride.personActs($0) }
            }
            .onAppear {
                ride.reduceMotion = reduceMotion
                ride.framing = { proxy.camera(framing: $0) }
                if !onTrip, let resting { ride.refit(resting) }
            }
            .onChange(of: reduceMotion) { _, new in ride.reduceMotion = new }
        }
    }
}

extension LocationRideMap {
    /// Bottom right: the mirror's floating pills, vertical. The zoom is one pill (+ over −); the whole-route
    /// toggle (only on a trip) morphs out of it as its own pill above.
    fileprivate var controls: some View {
        GlassEffectContainer(spacing: 8) {
            VStack(spacing: 8) {
                if onTrip {
                    ControlPill(axis: .vertical, glass: ("overview", glass)) {
                        Button(ride.following ? "location.map.show_whole_trip" : "location.map.follow",
                               symbol: ride.following ? "trail.fit-view" : "location.north.line.fill") { onOverview() }
                            .contentTransition(.symbolEffect(.replace))
                            .help(ride.following ? "location.map.show_whole_trip" : "location.map.follow")
                    }
                    .glassEffectTransition(.matchedGeometry)
                }
                ControlPill(axis: .vertical, glass: ("zoom", glass)) {
                    Button("location.map.zoom_in", systemImage: "plus") { ride.zoom(by: 0.5) }
                        .help("location.map.zoom_in")
                    Button("location.map.zoom_out", systemImage: "minus") { ride.zoom(by: 2) }
                        .help("location.map.zoom_out")
                }
            }
        }
        .animation(.snappy(duration: 0.35), value: onTrip)
        .padding(10)
    }
}
