import Foundation
import Testing
import TrailAndroidEmulator
@testable import TrailAndroidEmulatorTools
@testable import TrailAndroidToolsShared
import TrailRuntime
import TrailTools

@Suite("Android Emulator Location Tools")
struct AndroidEmulatorLocationToolProviderTests {
    @Test("Discovery reports set and Trail readback as ready and clear as unavailable")
    func truthfulDiscovery() throws {
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: AndroidEnvironmentCommandExecutor(),
        )

        let location = try #require(
            provider.environmentCapabilities.first { $0.id == .location },
        )
        #expect(location.status == .degraded)
        #expect(location.operations.map(\.id) == ["clear", "current", "set"])
        let clear = try #require(location.operations.first { $0.id == "clear" })
        #expect(clear.status == .unavailable)
        #expect(clear.diagnostic?.code == "android_location_clear_unavailable")
        let current = try #require(location.operations.first { $0.id == "current" })
        #expect(current.status == .ready)
        #expect(current.diagnostic == nil)
        let set = try #require(location.operations.first { $0.id == "set" })
        #expect(set.status == .ready)
        #expect(set.diagnostic == nil)
    }

    @Test("Set goes through the Emulator's gRPC setGps, longitude and latitude as given")
    func setUsesGrpcSetGps() async throws {
        let executor = AndroidEnvironmentCommandExecutor()
        let control = AndroidCameraFakeControl()
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: executor,
            cameraLocator: AndroidCameraFakeLocator(.live(control: control, environmentFile: Self.environmentFile)),
        )
        try await withAndroidEnvironmentSessionFixture { fixture in
            let coordinates = try LocationCoordinates(latitude: -23.55, longitude: -46.63)
            let toolbox = try TrailToolbox(providers: [provider])

            _ = try await toolbox.setLocation(coordinates, using: fixture.context.access)
            let readback = try await toolbox.currentLocation(using: fixture.context.access)

            let commands = await executor.recordedArguments()
            #expect(!commands.contains { $0.contains("geo") })
            let sets = await control.recordedGpsSets()
            #expect(sets.count == 1)
            #expect(sets.first?.latitude == -23.55)
            #expect(sets.first?.longitude == -46.63)
            #expect(
                readback.state
                    == LocationAppliedState.set(coordinates: coordinates, provenance: .direct, revision: 1)
            )
        }
    }

    @Test("An Emulator without a control endpoint fails with the reason, with no console fallback")
    func setWithoutControlEndpointFails() async throws {
        let executor = AndroidEnvironmentCommandExecutor()
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: executor,
            cameraLocator: Self.notStartedByTrail,
        )
        try await withAndroidEnvironmentSessionFixture { fixture in
            let toolbox = try TrailToolbox(providers: [provider])
            let coordinates = try LocationCoordinates(latitude: -23.55, longitude: -46.63)

            await #expect { try await toolbox.setLocation(coordinates, using: fixture.context.access) } throws: {
                ($0 as? TrailError)?.code == .capabilityUnavailable
            }
            #expect(!(await executor.recordedArguments()).contains { $0.contains("geo") })
        }
    }

    @Test("A Trail boot reports its own GPS fix, even one changed outside Trail")
    func deviceFixIsTheTruth() async throws {
        let control = AndroidCameraFakeControl()
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: AndroidEnvironmentCommandExecutor(),
            cameraLocator: AndroidCameraFakeLocator(.live(control: control, environmentFile: Self.environmentFile)),
        )
        try await withAndroidEnvironmentSessionFixture { fixture in
            let toolbox = try TrailToolbox(providers: [provider])
            let rio = try LocationCoordinates(latitude: -22.9068, longitude: -43.1729)

            _ = try await toolbox.setLocation(rio, using: fixture.context.access)
            await control.moveGPS(latitude: rio.latitude, longitude: rio.longitude)
            let applied = try await toolbox.currentLocation(using: fixture.context.access)
            #expect(applied.state == LocationAppliedState.set(coordinates: rio, provenance: .direct, revision: 1))

            await control.moveGPS(latitude: -23.5505, longitude: -46.6333)
            let moved = try await toolbox.currentLocation(using: fixture.context.access)
            #expect(
                moved.state == LocationAppliedState.set(
                    coordinates: try LocationCoordinates(latitude: -23.5505, longitude: -46.6333),
                    provenance: .direct,
                    revision: 0
                )
            )
        }
    }

    private static let notStartedByTrail = AndroidCameraFakeLocator(
        .staged(cameraBack: nil, environmentFile: environmentFile)
    )

    private static let environmentFile = AndroidEmulatorEnvironmentFile(
        avdDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("trail-location-tests.avd")
    )

    @Test("Clear fails with a typed capability error without touching ADB")
    func clearIsTypedUnavailable() async throws {
        let executor = AndroidEnvironmentCommandExecutor()
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: executor,
            cameraLocator: Self.notStartedByTrail,
        )
        try await withAndroidEnvironmentSessionFixture { fixture in

            do {
                try await provider.clearLocation(for: fixture.context)
                Issue.record("Expected Android location clear to be unavailable")
            } catch let error as TrailError {
                #expect(error.code == .capabilityUnavailable)
                #expect(error.details.contains(.init(key: "capability", value: "location")))
                #expect(error.details.contains(.init(key: "operation", value: "clear")))
            } catch {
                Issue.record("Expected TrailError, received \(error)")
            }

            #expect(await executor.recordedArguments().isEmpty)
        }
    }

    @Test("Unknown Trail-applied location fails typed without touching ADB")
    func unknownCurrentIsTypedUnavailable() async throws {
        let executor = AndroidEnvironmentCommandExecutor()
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: executor,
            cameraLocator: Self.notStartedByTrail,
        )
        try await withAndroidEnvironmentSessionFixture { fixture in
            let toolbox = try TrailToolbox(providers: [provider])

            do {
                _ = try await toolbox.currentLocation(using: fixture.context.access)
                Issue.record("Expected unknown Android location readback to be unavailable")
            } catch let error as TrailError {
                #expect(error.code == .capabilityUnavailable)
                #expect(error.details.contains(.init(key: "capability", value: "location")))
                #expect(error.details.contains(.init(key: "operation", value: "current")))
                #expect(error.details.contains(.init(key: "state", value: "unknown")))
            } catch {
                Issue.record("Expected TrailError, received \(error)")
            }

            #expect(await executor.recordedArguments().isEmpty)
        }
    }

    @Test("A reboot during location mutation fails the Session boot fence")
    func rebootDuringMutationFailsClosed() async throws {
        let executor = AndroidEnvironmentCommandExecutor(
            verificationBootIdentities: [
                "123e4567-e89b-42d3-a456-426614174000",
                "223e4567-e89b-42d3-a456-426614174000",
            ],
        )
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: executor,
            cameraLocator: AndroidCameraFakeLocator(.live(
                control: AndroidCameraFakeControl(),
                environmentFile: Self.environmentFile
            )),
        )
        try await withAndroidEnvironmentSessionFixture { fixture in
            let coordinates = try LocationCoordinates(latitude: -23.55, longitude: -46.63)

            do {
                try await provider.setLocation(coordinates, for: fixture.context)
                Issue.record("Expected the changed boot identity to fail closed")
            } catch let error as TrailError {
                #expect(error.code == .deviceChanged)
                #expect(error.retryable)
                #expect(error.details.contains {
                    $0.key == "actualBootIdentity"
                        && $0.value == "223e4567-e89b-42d3-a456-426614174000"
                })
            } catch {
                Issue.record("Expected TrailError, received \(error)")
            }

        }
    }
}
