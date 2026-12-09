import CoreLocation
import Foundation
import Observation
import QuartzCore
import TrailClient
import TrailLogging

/// The Location tab's one controller. It follows four topics of the daemon (`location`,
/// `locationTrip`, `locationTripPath`, `locationPlaces`): each delivers its snapshot on
/// subscribe and every later change, so nothing here reads or polls. One trip per device, driven
/// from any client; this controller only sends actions and shows what the topics say.
@MainActor
@Observable
final class LocationController {
    // MARK: Observed state (written only by the topics)

    private(set) var presentationState: LocationPresentationState = .inactive
    /// The simulated location. Titled with `applied.place` after a teleport to a place or an arrival.
    private(set) var applied: DesktopLocationApplied = .unknown
    /// The device's trip as last announced (nil until the first snapshot).
    private(set) var trip: LocationTripStatus?
    /// `CACurrentMediaTime()` when `trip` arrived: the anchor of the ride's dead reckoning.
    private(set) var tripReceivedAt: CFTimeInterval?
    /// The trip's road (revision 0 and no points when the device has none).
    private(set) var tripPath: LocationTripPath?
    /// Pinned first, then by last use, newest first.
    private(set) var recents: [SavedLocationPlace] = []
    /// The connection to the daemon dropped and is being re-established; what shows may be old.
    private(set) var isReconnecting = false

    // MARK: Interaction state

    /// The place the person picked (search result or recent): shows the Teleport / Go actions.
    private(set) var selected: LocationPlace?
    /// How "Go" travels; follows the trip's mode while one runs (any client may change it).
    private(set) var mode: LocationTravelMode = .car
    private(set) var searchResults: [LocationPlace] = []
    private(set) var isSearching = false
    /// A search that failed (not "no results", which is an empty `searchResults`).
    private(set) var searchError: PresentationError?
    /// The last action's error (teleport, start, pin…). Cleared by `dismissError()` and by the next action.
    var presentedError: PresentationError?
    private(set) var pendingActions = 0

    let deviceID: String
    /// Physical device: the person says "Use real location"; simulator or emulator: "Stop simulating".
    let isPhysical: Bool

    private let service: any DesktopLocationServicing
    private var followTasks: [Task<Void, Never>] = []
    private var searchTask: Task<Void, Never>?
    private var lifecycleRevision: UInt64 = 0
    private var isActive = false

    init(deviceID: String, isPhysical: Bool, service: any DesktopLocationServicing) {
        self.deviceID = deviceID
        self.isPhysical = isPhysical
        self.service = service
    }

    // MARK: Derived (for both view groups)

    var isBusy: Bool { pendingActions > 0 }
    var phase: LocationTripPhase { trip?.phase ?? .idle }
    /// A trip that owns the device now: tracing, moving or paused.
    var isTripActive: Bool { [.routing, .playing, .paused].contains(phase) }
    var isRouting: Bool { phase == .routing }
    /// Where the device stands when no trip moves it (and where it is when one does, as of the last step).
    var restingCoordinate: LocationCoordinates? { applied.coordinates }
    /// The simulated location is on: "Stop simulating" / "Use real location" has something to do.
    var isSimulating: Bool {
        if case .set = applied { true } else { isTripActive }
    }
    /// The road of the current trip, only when it matches the status's `pathRevision`; else empty
    /// (the strip says it is tracing while the phase is `.routing`).
    var roadPoints: [LocationCoordinates] {
        guard let tripPath, let revision = trip?.pathRevision, tripPath.pathRevision == revision else { return [] }
        return tripPath.points
    }
    var destination: LocationPlace? { trip?.destination ?? tripPath?.destination }
    /// Why the trip failed, or nil. Shown until the next trip starts.
    var tripFailure: LocalizedStringResource? {
        guard let trip, trip.phase == .failed else { return nil }
        return (trip.failureReason ?? .device).message
    }
    /// Straight-line metres from where the device is now (the trip's position, else the resting
    /// coordinate) to `coordinates`; nil while the device has no position.
    func distanceMeters(to coordinates: LocationCoordinates) -> Double? {
        guard let origin = (isTripActive ? trip?.currentCoordinates : nil) ?? restingCoordinate else { return nil }
        return CLLocation(latitude: origin.latitude, longitude: origin.longitude)
            .distance(from: CLLocation(latitude: coordinates.latitude, longitude: coordinates.longitude))
    }

    // MARK: Lifecycle

    func activate() async {
        guard !isActive else { return }
        isActive = true
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        presentationState = .loading
        presentedError = nil
        let deviceID = self.deviceID
        let service = self.service
        let location = await service.observeLocation(deviceID: deviceID)
        let trip = await service.observeLocationTrip(deviceID: deviceID)
        let tripPath = await service.observeLocationTripPath(deviceID: deviceID)
        let places = await service.observeLocationPlaces()
        guard isActive, revision == lifecycleRevision else { return }
        followTasks = [
            follow(location, name: "location") { $0.adopt(location: $1) },
            follow(trip, name: "locationTrip") { $0.adopt(trip: $1) },
            follow(tripPath, name: "locationTripPath") { $0.tripPath = $1 },
            follow(places, name: "locationPlaces") { $0.adopt(places: $1) },
        ]
    }

    func deactivate() async {
        await cancelWork()
        presentationState = .inactive
        presentedError = nil
    }

    /// Device removed or workspace closed: forgets everything.
    func stop() async {
        await cancelWork()
        presentationState = .inactive
        applied = .unknown
        trip = nil
        tripReceivedAt = nil
        tripPath = nil
        recents = []
        selected = nil
        searchResults = []
        presentedError = nil
        isReconnecting = false
    }

    func dismissError() { presentedError = nil }

    // MARK: Picking and searching

    func select(_ place: LocationPlace?) { selected = place }

    func select(_ saved: SavedLocationPlace) { selected = saved.place }

    /// Parses "lat, long" into a place with no name (the view titles it with the coordinates).
    func selectCoordinates(pairText: String) -> Bool {
        switch DesktopLocationCoordinate.parsePair(pairText) {
        case let .success(coordinate):
            do {
                selected = try LocationPlace(
                    name: "\(coordinate.latitudeText), \(coordinate.longitudeText)",
                    coordinates: LocationCoordinates(latitude: coordinate.latitude, longitude: coordinate.longitude)
                )
            } catch {
                // parsePair already range-checks; a rejection here is a contract mismatch, shown as invalid input.
                DesktopLog.application.debug("Location coordinate pair rejected by the contract code=\(error: error)")
                presentedError = PresentationError(
                    kind: .invalidRequest,
                    localizationKey: "location.error.invalid_coordinates",
                    technicalCode: "location_invalid_coordinates",
                    retryable: false
                )
                return false
            }
            presentedError = nil
            return true
        case let .failure(error):
            presentedError = PresentationError(
                kind: .invalidRequest,
                localizationKey: "location.error.invalid_coordinates",
                technicalCode: error.technicalCode,
                retryable: false
            )
            return false
        }
    }

    /// Searches places near the device (replaces a search in flight). Empty text clears the results.
    func search(_ query: String) {
        searchTask?.cancel()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchError = nil
        guard !text.isEmpty else {
            searchResults = []
            isSearching = false
            searchTask = nil
            return
        }
        isSearching = true
        let service = self.service
        let deviceID = self.deviceID
        searchTask = Task { [weak self] in
            do {
                let places = try await service.searchLocationPlaces(query: text, deviceID: deviceID, limit: nil)
                try Task.checkCancellation()
                self?.searchResults = places
                self?.isSearching = false
            } catch is CancellationError {
                DesktopLog.application.debug("Location search cancelled")
            } catch {
                DesktopLog.application.error("Location search failed query_length=\(text.count, privacy: .public) code=\(error: error)")
                guard !Task.isCancelled else { return }
                self?.searchResults = []
                self?.searchError = PresentationError.map(error)
                self?.isSearching = false
            }
        }
    }

    func clearSearch() { search("") }

    // MARK: Actions on the device

    /// Teleports to `place` (ends a running trip; the place goes to the recents).
    func teleport(_ place: LocationPlace) {
        perform("teleport") { service, deviceID in
            try await service.teleport(deviceID: deviceID, coordinates: place.coordinates, place: place)
        }
    }

    func teleport(to coordinates: LocationCoordinates) {
        perform("teleport") { service, deviceID in
            try await service.teleport(deviceID: deviceID, coordinates: coordinates, place: nil)
        }
    }

    /// Starts a trip to `place` in `mode` (default: the current `mode`); replaces a running one.
    func startTrip(to place: LocationPlace, mode: LocationTravelMode? = nil) {
        startTrip(to: .place(place), mode: mode)
    }

    func startTrip(to destination: LocationTripDestination, mode: LocationTravelMode? = nil) {
        let mode = mode ?? self.mode
        self.mode = mode
        perform("start_trip") { service, deviceID in
            try await service.startLocationTrip(deviceID: deviceID, destination: destination, mode: mode)
        }
    }

    func pause() { control(.pause, mode: nil) }

    func resume() { control(.resume, mode: nil) }

    /// Ends the trip where it stands; the device keeps that position.
    func endTrip() { control(.stop, mode: nil) }

    /// The travel picker: with a trip running only its speed changes; otherwise it sets what "Go" uses.
    func setMode(_ newMode: LocationTravelMode) {
        mode = newMode
        guard isTripActive else { return }
        control(.configure, mode: newMode)
    }

    /// "Stop simulating" (simulator, emulator) / "Use real location" (physical): ends the trip and
    /// clears the simulated location.
    func stopSimulating() {
        perform("clear") { service, deviceID in
            try await service.clearLocation(deviceID: deviceID)
        }
    }

    // MARK: Recents

    func pin(_ saved: SavedLocationPlace) { setPinned(saved, true) }

    func unpin(_ saved: SavedLocationPlace) { setPinned(saved, false) }

    func remove(_ saved: SavedLocationPlace) {
        perform("delete_place") { service, _ in try await service.deletePlace(id: saved.id) }
    }

    /// Pins a place that came from a search: reuses the recent with the same coordinates, else adds one.
    func pin(_ place: LocationPlace) {
        let existing = recents.first { $0.coordinates == place.coordinates }
        perform("pin_place") { service, _ in
            try await service.savePlace(place, id: existing?.id, pinned: true)
        }
    }

    // MARK: Internals

    private func setPinned(_ saved: SavedLocationPlace, _ pinned: Bool) {
        perform("set_pinned") { service, _ in try await service.setPlacePinned(id: saved.id, pinned: pinned) }
    }

    private func control(_ action: LocationTripControlAction, mode: LocationTravelMode?) {
        perform("trip_control") { service, deviceID in
            try await service.controlLocationTrip(deviceID: deviceID, action: action, mode: mode)
        }
    }

    /// One action: the person's click is the consent. The result arrives by the topics, not by the reply.
    private func perform(
        _ name: StaticString,
        _ operation: @escaping @Sendable (any DesktopLocationServicing, String) async throws -> Void
    ) {
        presentedError = nil
        pendingActions += 1
        let service = self.service
        let deviceID = self.deviceID
        Task { [weak self] in
            do {
                try await DeviceEffectConfirmation.run(confirmed: true) {
                    try await operation(service, deviceID)
                }
            } catch is CancellationError {
                DesktopLog.application.debug("Location action cancelled action=\(name, privacy: .public)")
            } catch {
                DesktopLog.application.error("Location action failed action=\(name, privacy: .public) code=\(error: error)")
                self?.presentedError = PresentationError.map(error)
            }
            self?.pendingActions -= 1
        }
    }

    private func follow<Value: Sendable>(
        _ stream: AsyncThrowingStream<DesktopObserved<Value>, any Error>,
        name: StaticString,
        adopt: @escaping @MainActor (LocationController, Value) -> Void
    ) -> Task<Void, Never> {
        Task { [weak self] in
            do {
                for try await observed in stream {
                    guard let self else { return }
                    switch observed {
                    case let .value(value):
                        isReconnecting = false
                        adopt(self, value)
                    case let .stale(error):
                        isReconnecting = true
                        DesktopLog.application.debug("Location follow is reconnecting topic=\(name, privacy: .public) code=\(error: error)")
                    case .current:
                        isReconnecting = false
                    case .gap:
                        DesktopLog.application.debug("Location follow gap topic=\(name, privacy: .public)")
                    }
                }
            } catch is CancellationError {
                DesktopLog.application.debug("Location follow cancelled topic=\(name, privacy: .public)")
            } catch {
                // The client reconnects by itself; an end here leaves the last reading shown.
                DesktopLog.application.error("Location follow ended topic=\(name, privacy: .public) code=\(error: error)")
                self?.presentationState = .failed(PresentationError.map(error))
            }
        }
    }

    private func adopt(location reading: DesktopLocationReading) {
        switch reading {
        case let .applied(result):
            switch result.state {
            case let .set(coordinates, provenance, _):
                applied = .set(coordinates: coordinates, place: result.place, provenance: provenance)
            case .cleared:
                applied = .cleared
            }
            presentationState = .ready
        case .unknown:
            applied = .unknown
            presentationState = .ready
        case let .failed(error):
            DesktopLog.application.error("Location reading unavailable code=\(error: error)")
            presentationState = .failed(PresentationError.map(error))
        }
    }

    private func adopt(trip status: LocationTripStatus) {
        trip = status
        tripReceivedAt = CACurrentMediaTime()
        if let tripMode = status.mode, [.routing, .playing, .paused].contains(status.phase) {
            mode = tripMode
        }
    }

    private func adopt(places snapshot: LocationPlacesSnapshot) {
        recents = snapshot.places.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            return $0.lastUsedAt > $1.lastUsedAt
        }
    }

    private func cancelWork() async {
        isActive = false
        lifecycleRevision &+= 1
        let tasks = followTasks
        followTasks = []
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
        tasks.forEach { $0.cancel() }
        for task in tasks { await task.value }
    }
}
