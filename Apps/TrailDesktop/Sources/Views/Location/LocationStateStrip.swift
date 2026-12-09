import CoreLocation
import SwiftUI
import TrailClient
import TrailLogging

/// The state of the simulated location on top of the tab. At rest: where the device is and the way back to
/// real. During a trip: the title takes the full width, then progress, then travel mode, pause and end.
/// Everything shown comes from the controller (its topics); the strip only draws it.
struct LocationStateStrip: View {
    let controller: LocationController

    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The arrival moment: the strip says so for a few seconds, then goes back to the coordinates.
    @State private var showsArrival = false
    @State private var arrivals = 0
    @State private var arrivalTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // One fixed layout per state, no ViewThatFits: measuring both candidates while the inspector width
            // changed fed back into the inspector's own width and the resize never settled (hang, 100% CPU).
            if !controller.isTripActive, controller.isSimulating {
                HStack(alignment: .center, spacing: 8) {
                    stateSummary(titleLines: 2)
                        .layoutPriority(1)
                    Spacer(minLength: 8)
                    realLocationButton
                }
            } else {
                stateSummary(titleLines: 2)
            }
            if controller.isTripActive {
                ProgressView(value: min(max(controller.trip?.fractionCompleted ?? 0, 0), 1))
                    .animation(reduceMotion ? nil : .linear(duration: 1), value: controller.trip?.fractionCompleted)
                    .transition(.opacity)
                HStack(spacing: 8) {
                    tripControls
                    Spacer(minLength: 8)
                    realLocationButton
                }
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .onChange(of: controller.phase) { _, phase in
            arrivalTask?.cancel()
            guard phase == .completed else {
                showsArrival = false
                return
            }
            arrivals += 1
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { showsArrival = true }
            arrivalTask = Task {
                do {
                    try await Task.sleep(for: .seconds(4))
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { showsArrival = false }
                } catch {
                    DesktopLog.application.debug("Location arrival notice cancelled code=\(error: error)")
                }
            }
        }
    }

    // MARK: Summary

    private func stateSummary(titleLines: Int) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: controller.isSimulating ? "location.fill" : "location")
                .foregroundStyle(controller.isSimulating ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .symbolEffect(.bounce, value: arrivals)
                .contentTransition(.symbolEffect(.replace))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                titleText
                    .lineLimit(titleLines)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(titleText)
                detailText
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(titleLines)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private var titleText: Text {
        if controller.isTripActive {
            return Text("location.trip.title \(controller.destination?.name ?? "")")
        }
        switch controller.applied {
        case let .set(_, place, provenance):
            if let place { return Text(verbatim: place.name) }
            return provenance == .trip ? Text("location.state.stopped") : Text("location.state.coordinate")
        case .unknown, .cleared:
            return controller.isPhysical ? Text("location.state.real") : Text("location.state.none")
        }
    }

    private var detailText: Text {
        if controller.isRouting { return Text("location.trip.tracing") }
        if let failure = controller.tripFailure, !controller.isTripActive { return Text(failure) }
        if let trip = controller.trip, controller.isTripActive {
            let distance = distanceText(trip.remainingMeters)
            if trip.phase == .paused { return Text("location.trip.paused \(distance)") }
            let seconds = trip.remainingSeconds
                ?? trip.remainingMeters / max(trip.effectiveSpeedMetersPerSecond ?? 1, 0.1)
            return Text("location.trip.eta \(durationText(seconds)) \(distance)")
        }
        if showsArrival { return Text("location.trip.arrived") }
        if let coordinates = controller.restingCoordinate {
            return Text(verbatim: Self.coordinateText(coordinates))
        }
        return controller.isPhysical
            ? Text("location.state.none.detail_physical")
            : Text("location.state.none.detail_simulator")
    }

    // MARK: Controls

    /// A physical device goes back to its own GPS; a simulator or emulator has none.
    @ViewBuilder
    private var realLocationButton: some View {
        if controller.isPhysical {
            Button("location.use_real") { controller.stopSimulating() }
                .fixedSize()
        } else {
            Button("location.stop_simulating") { controller.stopSimulating() }
                .fixedSize()
        }
    }

    @ViewBuilder
    private var tripControls: some View {
        Picker("location.travel", selection: Binding(get: { controller.mode }, set: { controller.setMode($0) })) {
            ForEach(LocationTravelMode.allCases) { mode in
                Label { Text(mode.title) } icon: { Image(systemName: mode.symbolName) }
                    .tag(mode)
            }
        }
        // As the approved mock: four icons in a segmented control (the mode's name is each segment's label).
        .pickerStyle(.segmented)
        .labelStyle(.iconOnly)
        .labelsHidden()
        .fixedSize()
        // A control group gives the two icon buttons the same height as the picker and the text button.
        ControlGroup {
            if controller.phase == .paused {
                Button("location.trip.resume", systemImage: "play.fill") { controller.resume() }
                    .help("location.trip.resume")
            } else {
                Button("location.trip.pause", systemImage: "pause.fill") { controller.pause() }
                    .disabled(controller.isRouting)
                    .help("location.trip.pause")
            }
            Button("location.trip.end", systemImage: "stop.fill") { controller.endTrip() }
                .help("location.trip.end.help")
        }
        .labelStyle(.iconOnly)
        .fixedSize()
    }

    // MARK: Formatting

    private func distanceText(_ meters: Double) -> String {
        Measurement(value: meters, unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .road).locale(locale))
    }

    private func durationText(_ seconds: Double) -> String {
        Duration.seconds(max(seconds, 60).rounded())
            .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated, maximumUnitCount: 2).locale(locale))
    }

    static func coordinateText(_ coordinates: LocationCoordinates) -> String {
        String(
            format: "%.5f, %.5f",
            locale: Locale(identifier: "en_US_POSIX"),
            coordinates.latitude,
            coordinates.longitude
        )
    }
}
