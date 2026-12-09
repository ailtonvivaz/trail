import CoreLocation
import MapKit
import Observation
import QuartzCore
import SwiftUI
import TrailClient

func locationBearing(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
    let lat1 = a.latitude * .pi / 180, lat2 = b.latitude * .pi / 180
    let dLon = (b.longitude - a.longitude) * .pi / 180
    let y = sin(dLon) * cos(lat2)
    let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
    return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
}

func locationMeters(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
    CLLocation(latitude: a.latitude, longitude: a.longitude)
        .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
}

/// One camera pose, so the ride can blend two of them itself, frame by frame.
struct RidePose: Equatable {
    var latitude: Double
    var longitude: Double
    var distance: Double
    var heading: Double
    var pitch: Double

    var centre: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    var camera: MapCamera { .init(centerCoordinate: centre, distance: distance, heading: heading, pitch: pitch) }

    init(centre: CLLocationCoordinate2D, distance: Double, heading: Double, pitch: Double) {
        latitude = centre.latitude
        longitude = centre.longitude
        self.distance = distance
        self.heading = heading
        self.pitch = pitch
    }

    init(_ camera: MapCamera) {
        self.init(centre: camera.centerCoordinate, distance: camera.distance, heading: camera.heading, pitch: camera.pitch)
    }

    /// `t` 0...1. The distance blends in log space (a zoom reads even), the heading by the short way round.
    func blended(to other: RidePose, _ t: Double) -> RidePose {
        let turn = (other.heading - heading + 540).truncatingRemainder(dividingBy: 360) - 180
        return .init(centre: .init(latitude: latitude + (other.latitude - latitude) * t,
                                   longitude: longitude + (other.longitude - longitude) * t),
                     distance: exp(log(max(distance, 1)) + (log(max(other.distance, 1)) - log(max(distance, 1))) * t),
                     heading: (heading + turn * t + 360).truncatingRemainder(dividingBy: 360),
                     pitch: pitch + (other.pitch - pitch) * t)
    }
}

/// The trip as the map shows it. The daemon plays the trip; the ride only shows it: from each status it takes the
/// road, the distance travelled and the speed, and every display frame it dead-reckons where the device is
/// (last distance + speed x time since the status, at most 1.25 s ahead, never backwards, never past the end),
/// and while following puts the camera there with no animation (MapKit doesn't interpolate an annotation's
/// coordinate, and a SwiftUI camera animation restarted at each step stops and starts). Eased moves (start, whole
/// route ⇄ close, back after a zoom) are blended here too, pose by pose, so the next frame never cancels them.
///
/// The price: a camera set every frame also cancels what MapKit itself animates, and SwiftUI's `Map` doesn't say
/// when the person is about to move the camera. So the ride watches the person's input on the map (`personActs`)
/// and lets go of the camera while it lasts.
///
/// Observation is per property: the map reads `camera`, `position` and `puckHeading` (every frame); the tab reads
/// `following`.
@Observable @MainActor
final class LocationRide {
    // MARK: Read by the map, written every frame

    var camera: MapCameraPosition = .automatic
    /// Where the device is on the road, to the frame; nil with no road.
    private(set) var position: CLLocationCoordinate2D?
    /// Direction of travel on screen: along the road minus where the camera faces.
    private(set) var puckHeading: Double?
    /// The road as one overlay object, so a redraw of the map doesn't rebuild the line.
    private(set) var line: MKPolyline?

    /// The camera rides with the position; false = it stays where the person (or the whole-route view) left it.
    var following = true

    // MARK: Set by the map

    @ObservationIgnored var reduceMotion = false
    /// The camera that frames a region in this map (the map knows its size and what covers it).
    @ObservationIgnored var framing: ((MKCoordinateRegion) -> MapCamera)?

    // MARK: Trip state (not observed: written every frame)

    /// A trip is on (going, paused or just arrived) and its road is known.
    @ObservationIgnored var active = false
    @ObservationIgnored private var running = false
    @ObservationIgnored private var speed = 0.0
    @ObservationIgnored private var road: [CLLocationCoordinate2D] = []
    @ObservationIgnored private var cumulative: [Double] = []
    /// What the last status said, and when it arrived.
    @ObservationIgnored private var reportedMeters = 0.0
    @ObservationIgnored private var receivedAt: CFTimeInterval = 0
    @ObservationIgnored private var meters = 0.0
    /// How close the ride is filmed; the person's zoom while riding changes it and it stays for the trip.
    @ObservationIgnored private var distance = 600.0
    @ObservationIgnored private var lastFrame: CFTimeInterval?
    /// Heading of the ride camera, eased towards the road's, so a corner turns instead of snapping.
    @ObservationIgnored private var course: Double?
    /// The camera as the map last reported it, whoever moved it.
    @ObservationIgnored private var seen: RidePose?
    /// The camera as the ride last set it.
    @ObservationIgnored private var written: RidePose?
    /// An eased move in progress; `to` nil = towards the riding camera, which keeps moving.
    @ObservationIgnored private var flight: (from: RidePose, to: RidePose?, start: CFTimeInterval, duration: Double, easesIn: Bool)?
    /// The person has a hand on the map: the ride leaves the camera alone until this time, then eases back behind
    /// the position (unless they dragged it away, which stops following).
    @ObservationIgnored private var holdUntil: CFTimeInterval = 0
    @ObservationIgnored private var easeBackAfterHold = false
    /// The mouse button is down on the map.
    @ObservationIgnored private var pressing = false
    /// The camera changed distance in this hold: a zoom (which may also move the centre), not a drag.
    @ObservationIgnored private var zoomedInHold = false
    /// Which way the distance went while the button was down: -1 in, 1 out.
    @ObservationIgnored private var pressZoom = 0.0
    /// Just after an eased move the map still reports its last poses: not the person.
    @ObservationIgnored private var settledAt: CFTimeInterval = 0

    private static let pitch = 50.0
    private static let moveDuration = 0.4
    private static let placeSpan = 0.006
    private static let maxLead = 1.25

    private var length: Double { cumulative.last ?? 0 }

    /// The precise position, for actions (not tracked by a view that reads it inside an action).
    private var here: CLLocationCoordinate2D? { length > 0 ? point(atMeters: meters) : nil }

    // MARK: Status from the daemon

    /// Called by the tab whenever the trip status or the path changes. `road` is the path only when its revision
    /// matches the status (the controller's `roadPoints`), else empty.
    func sync(status: LocationTripStatus?, receivedAt: CFTimeInterval, road newRoad: [CLLocationCoordinate2D]) {
        let roadChanged = newRoad.count != road.count
            || newRoad.first.map({ $0.latitude != road.first?.latitude || $0.longitude != road.first?.longitude }) == true
            || newRoad.last.map({ $0.latitude != road.last?.latitude || $0.longitude != road.last?.longitude }) == true
        if roadChanged { setRoad(newRoad) }

        guard let status, length > 0 else {
            running = false
            active = false
            return
        }
        let phase = status.phase
        active = phase == .playing || phase == .paused || phase == .completed
        running = phase == .playing
        speed = max(status.effectiveSpeedMetersPerSecond ?? 0, 0)
        reportedMeters = min(max(status.distanceMeters, 0), length)
        self.receivedAt = receivedAt
        // Never backwards while playing (a late status says where the device was); a long way back = a new trip.
        if roadChanged || !running || reportedMeters < meters - 50 { meters = reportedMeters }
        position = here
    }

    /// A new road clears the camera's trip state; an empty one clears the trip.
    private func setRoad(_ points: [CLLocationCoordinate2D]) {
        let usable = points.count > 1 ? points : []
        road = usable
        line = usable.isEmpty ? nil : MKPolyline(coordinates: usable, count: usable.count)
        cumulative = usable.isEmpty
            ? []
            : zip(usable, usable.dropFirst()).reduce(into: [0.0]) { $0.append($0[$0.count - 1] + locationMeters($1.0, $1.1)) }
        flight = nil
        course = nil
        lastFrame = nil
        meters = 0
        reportedMeters = 0
        position = nil
        puckHeading = nil
        if !usable.isEmpty { following = true }
    }

    /// The point at `target` metres of the road's LENGTH (not of its point count: MapKit packs points in curves).
    private func point(atMeters target: Double) -> CLLocationCoordinate2D {
        guard road.count > 1, cumulative.count == road.count else { return road.first ?? .init() }
        let clamped = min(max(target, 0), length)
        var low = 0, high = cumulative.count - 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if cumulative[middle] <= clamped { low = middle } else { high = middle }
        }
        let step = cumulative[high] - cumulative[low]
        let t = step > 0 ? (clamped - cumulative[low]) / step : 0
        return .init(latitude: road[low].latitude + (road[high].latitude - road[low].latitude) * t,
                     longitude: road[low].longitude + (road[high].longitude - road[low].longitude) * t)
    }

    /// Bearing of the road `ahead` metres in front; nil at its very end.
    private func roadBearing(ahead: Double) -> Double? {
        let from = meters + ahead > length ? max(length - ahead, 0) : meters
        let a = point(atMeters: from), b = point(atMeters: from + ahead)
        return locationMeters(a, b) > 0.5 ? locationBearing(from: a, to: b) : nil
    }

    // MARK: Camera moves

    /// Ride close behind the position, getting there in one eased move.
    func follow() {
        following = true
        easeBackAfterHold = false
        zoomedInHold = false
        pressing = false
        holdUntil = 0
        fly(to: nil, duration: Self.moveDuration)
    }

    /// The whole remaining route in view, camera still.
    func showRemaining() {
        following = false
        guard let here, let framing else { return }
        let rest = [here] + road.enumerated().filter { cumulative[$0.offset] > meters }.map(\.element)
        fly(to: RidePose(framing(Self.region(around: rest, margin: 1.5, minimumSpan: 0.01))), duration: Self.moveDuration)
    }

    /// The zoom buttons. Riding: the ride keeps following at the new distance (it stays for the trip), eased from
    /// wherever the camera is. Otherwise the camera zooms where it is.
    func zoom(by factor: Double) {
        guard let seen else { return }
        if active, following, length > 0 {
            distance = min(max(distance * factor, 150), 20_000)
            holdUntil = 0
            pressing = false
            easeBackAfterHold = false
            zoomedInHold = false
            fly(to: nil, duration: 0.3)
            return
        }
        var target = seen
        target.distance = min(max(seen.distance * factor, 150), 2_000_000)
        land()
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) { camera = .camera(target.camera) }
    }

    /// Frame these points (a route, a result list) with no trip riding.
    func fit(_ points: [CLLocationCoordinate2D]) {
        guard !points.isEmpty else { return }
        land()
        let region = Self.region(around: points, margin: 1.5, minimumSpan: Self.placeSpan)
        move(to: framing.map { MapCameraPosition.camera($0(region)) } ?? .region(region))
    }

    /// Centre a place at the default place span.
    func refit(_ coordinate: CLLocationCoordinate2D) {
        land()
        let region = MKCoordinateRegion(center: coordinate, span: .init(latitudeDelta: Self.placeSpan, longitudeDelta: Self.placeSpan))
        move(to: framing.map { MapCameraPosition.camera($0(region)) } ?? .region(region))
    }

    private func move(to position: MapCameraPosition) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) { camera = position }
    }

    private static func region(around points: [CLLocationCoordinate2D], margin: Double, minimumSpan: Double) -> MKCoordinateRegion {
        let lats = points.map(\.latitude), lons = points.map(\.longitude)
        return MKCoordinateRegion(
            center: .init(latitude: (lats.min()! + lats.max()!) / 2, longitude: (lons.min()! + lons.max()!) / 2),
            span: .init(latitudeDelta: max((lats.max()! - lats.min()!) * margin, minimumSpan),
                        longitudeDelta: max((lons.max()! - lons.min()!) * margin, minimumSpan)))
    }

    /// The tab is about to move the camera itself (a fit): drop any move of the ride.
    func land() {
        flight = nil
        written = nil
        easeBackAfterHold = false
        zoomedInHold = false
        pressing = false
        holdUntil = 0
    }

    /// `easesIn` false = starts at full speed and only slows to land (takes over a camera that is already moving).
    private func fly(to target: RidePose?, duration: Double, easesIn: Bool = true) {
        // From where the camera is now; with no report yet the next frame just sets the target.
        guard let from = seen ?? written else { flight = nil; return }
        flight = (from, target, lastFrame ?? CACurrentMediaTime(), reduceMotion ? 0 : duration, easesIn)
    }

    private func write(_ pose: RidePose) {
        guard pose != written else { return }
        written = pose
        camera = .camera(pose.camera)
    }

    // MARK: Every display frame

    func frame(at now: CFTimeInterval) {
        let elapsed = min(max(now - (lastFrame ?? now), 0), 0.1)
        lastFrame = now
        if length > 0 {
            if running {
                let lead = min(max(now - receivedAt, 0), Self.maxLead)
                meters = min(max(meters, reportedMeters + speed * lead), length)
                position = here
            }
            let facing = seen?.heading ?? 0
            if let bearing = roadBearing(ahead: 15) {
                let onScreen = bearing - facing
                if puckHeading.map({ abs($0 - onScreen) > 0.05 }) ?? true { puckHeading = onScreen }
            }
        }

        // The riding camera: behind the position, turned to the road a little ahead.
        var riding: RidePose?
        if let here {
            if let ahead = roadBearing(ahead: 40) {
                if let from = course, !reduceMotion {
                    let turn = (ahead - from + 540).truncatingRemainder(dividingBy: 360) - 180
                    course = (from + turn * (1 - exp(-elapsed / 0.3)) + 360).truncatingRemainder(dividingBy: 360)
                } else {
                    course = ahead
                }
            }
            riding = RidePose(centre: here, distance: distance, heading: course ?? 0, pitch: Self.pitch)
        }

        if let move = flight {
            guard let target = move.to ?? riding else { flight = nil; return }
            let t = move.duration > 0 ? min(max((now - move.start) / move.duration, 0), 1) : 1
            // Ease in and out (smoothstep): one move, no step at either end.
            write(move.from.blended(to: target, move.easesIn ? t * t * (3 - 2 * t) : 1 - (1 - t) * (1 - t)))
            if t >= 1 {
                flight = nil
                settledAt = now
            }
        } else if active, following, let riding, !pressing, now >= holdUntil {
            if easeBackAfterHold {
                zoomedInHold = false
                // The zoom ended: back behind the position at the new distance, eased (it drifted meanwhile).
                easeBackAfterHold = false
                fly(to: nil, duration: 0.25)
            } else {
                write(riding)
            }
        }
    }

    // MARK: What the person does to the camera

    /// The person's input on the map (click, drag, scroll, pinch). A camera set by the ride on the next frame
    /// cancels a zoom MapKit has just started, so input takes the ride's hand off the camera for a moment; what the
    /// camera does meanwhile says what it was (see `observe`).
    func personActs(_ input: LocationFrameTicker.Input) {
        guard active, following, length > 0 else { return }
        let now = CACurrentMediaTime()
        switch input {
        case .pressed:
            pressing = true
            pressZoom = 0
        case .released:
            guard pressing else { return }
            pressing = false
            if pressZoom != 0, let seen {
                // The zoom stepper: MapKit draws nothing for the first 150-350 ms and the ride would stand still
                // all that time. From the release on the ride finishes the zoom itself and keeps riding.
                distance = min(max(seen.distance * (pressZoom < 0 ? 0.6 : 1 / 0.6), 150), 20_000)
                holdUntil = 0
                easeBackAfterHold = false
                zoomedInHold = false
                fly(to: nil, duration: 0.3, easesIn: false)
                return
            }
            holdUntil = max(holdUntil, now + 0.35)
        case .gesture:
            holdUntil = max(holdUntil, now + 0.35)
        }
        flight = nil
        easeBackAfterHold = true
    }

    /// Every change of the map's camera, ours or the person's. While riding, ours keep the distance and the
    /// centre on the position, so: another distance = the person zoomed (stepper, pinch, scroll) → keep riding at
    /// it; the centre away from where we put it = the person dragged → stop following.
    func observe(_ camera: MapCamera) {
        let pose = RidePose(camera)
        seen = pose
        guard active, following, flight == nil, let written, length > 0 else { return }
        let now = CACurrentMediaTime()
        guard now - settledAt > 0.15 else { return }
        if abs(pose.distance - distance) > distance * 0.004 {
            if pressing { pressZoom = pose.distance < distance ? -1 : 1 }
            distance = min(max(pose.distance, 150), 20_000)
            holdUntil = max(holdUntil, now + 0.3)
            easeBackAfterHold = true
            zoomedInHold = true
        } else if !zoomedInHold, locationMeters(pose.centre, written.centre) > max(distance * 0.02, 4) {
            pressing = false
            easeBackAfterHold = false
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { following = false }
        }
    }
}
