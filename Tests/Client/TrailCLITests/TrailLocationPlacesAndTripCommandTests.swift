import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

struct TrailLocationPlacesAndTripCommandTests {
    @Test("trip configure forwards the action and the mode")
    func tripConfigureForwardsOptions() async throws {
        let recorded = RecordedLocationCall()
        var location = TrailCommandLocationEnvironment()
        location.controlTrip = { deviceID, action, mode in
            recorded.value.withLock {
                $0 = "\(deviceID) \(action.rawValue) \(String(describing: mode?.rawValue))"
            }
            return playingStatus
        }

        try await TrailCommand.execute(
            arguments: ["location", "trip", "configure", "--mode", "walk", "--device", "7639"],
            environment: makeLocationEnvironment(location)
        )

        #expect(recorded.value.withLock { $0 } == "7639 configure Optional(\"walk\")")
    }


    @Test("trip start reads latitude,longitude, text, or --place-id, as the MCP tool does")
    func tripStartDestinations() async throws {
        let cases: [(arguments: [String], expected: String)] = [
            (["48.85,2.35"], "coordinates car"),
            (["-23.55,-46.63"], "coordinates car"),
            (["Ibirapuera Park"], "query car"),
            (["11111111-2222-3333-4444-555555555555"], "query car"),
            (["--place-id", "I123"], "placeID car"),
        ]
        for testCase in cases {
            let recorded = RecordedLocationCall()
            var location = TrailCommandLocationEnvironment()
            location.startTrip = { _, destination, mode in
                let kind = switch destination {
                case .coordinates: "coordinates"
                case .query: "query"
                case .placeID: "placeID"
                case .place: "place"
                }
                recorded.value.withLock { $0 = "\(kind) \(mode.rawValue)" }
                return playingStatus
            }

            try await TrailCommand.execute(
                arguments: ["location", "trip", "start"] + testCase.arguments
                    + ["--mode", "car", "--device", "7639", "--confirm"],
                environment: makeLocationEnvironment(location)
            )

            #expect(recorded.value.withLock { $0 } == testCase.expected)
        }
    }

    @Test("trip start needs exactly one destination")
    func tripStartNeedsOneDestination() async throws {
        for extra in [[], ["Park", "--place-id", "I123"]] as [[String]] {
            await #expect(throws: (any Error).self) {
                try await TrailCommand.execute(
                    arguments: ["location", "trip", "start"] + extra
                        + ["--mode", "car", "--device", "7639", "--confirm"],
                    environment: makeLocationEnvironment(TrailCommandLocationEnvironment())
                )
            }
        }
    }
}

private let playingStatus = LocationTripStatus(
    deviceID: "ios-simulator:canonical",
    phase: .playing,
    currentSegmentIndex: nil,
    currentCoordinates: nil,
    elapsedMilliseconds: 0,
    distanceMeters: 0,
    pathDistanceMeters: 100,
    remainingMeters: 100,
    fractionCompleted: 0,
    mode: .walk,
    effectiveSpeedMetersPerSecond: nil,
    failureDescription: nil,
    metadata: .init(protocolVersion: .current, correlationID: "trip")
)

private final class RecordedLocationCall: Sendable {
    let value = Mutex("")
}

private func makeLocationEnvironment(
    _ location: TrailCommandLocationEnvironment
) -> TrailCommandEnvironment {
    TrailCommandEnvironment(
        daemonStatus: { .stopped },
        ensureDaemon: { throw unexpected() },
        shutdownDaemon: { throw unexpected() },
        devices: { throw unexpected() },
        sessions: { throw unexpected() },
        probeSession: { _ in throw unexpected() },
        location: location,
        openSessionHold: { _ in throw unexpected() },
        waitForInterrupt: {},
        writeStandardOutput: { _ in },
        writeStandardError: { _ in }
    )
}

private func unexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected Location CLI test operation.")
}
