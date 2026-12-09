import Foundation
import Testing
import TrailAndroidEmulatorControl
import TrailAndroidEmulator
import TrailRuntime
import TrailTools

@testable import TrailAndroidEmulatorTools
@testable import TrailAndroidToolsShared

@Suite("Android Emulator Tools boot fence")
struct AndroidEmulatorToolsBootFenceTests {
    private static let sessionBootIdentity = "123e4567-e89b-42d3-a456-426614174000"
    private static let replacementBootIdentity = "223e4567-e89b-42d3-a456-426614174000"

    @Test("Session boot identity fences ADB resolution and retires the stale generation")
    func sessionBootIdentityFencesInstanceResolution() async throws {
        try await withAndroidEnvironmentSessionFixture { fixture in
            let staleSessionID = fixture.handle.access.sessionID
            let staleGeneration = fixture.handle.access.generation
            let executor = AndroidEnvironmentCommandExecutor(
                bootIdentity: Self.replacementBootIdentity,
            )
            let provider = AndroidEmulatorToolsProvider(
                tools: androidEnvironmentHostTools(),
                commandExecutor: executor,
            )

            #expect(fixture.handle.access.bootIdentity == Self.sessionBootIdentity)

            var observedError: TrailError?
            do {
                _ = try await provider.requireInstance(for: fixture.context)
                Issue.record("A resolver on another boot must not satisfy the Session fence")
            } catch let error as TrailError {
                observedError = error
            } catch {
                Issue.record("Expected TrailError, received \(error)")
            }

            #expect(observedError?.code == .deviceChanged)
            #expect(
                observedError?.details.contains(
                    .init(key: "expectedBootIdentity", value: Self.sessionBootIdentity),
                ) == true,
            )
            #expect(
                observedError?.details.contains(
                    .init(key: "actualBootIdentity", value: Self.replacementBootIdentity),
                ) == true,
            )
            await expectRetired(
                fixture,
                sessionID: staleSessionID,
                generation: staleGeneration,
            )
        }
    }

    @Test("Finite Location mutation never publishes success after its boot fence changes")
    func finiteLocationMutationDoesNotPublishSuccessAcrossBoots() async throws {
        try await withAndroidEnvironmentSessionFixture { fixture in
            let staleSessionID = fixture.handle.access.sessionID
            let staleGeneration = fixture.handle.access.generation
            let executor = AndroidEnvironmentCommandExecutor(
                verificationBootIdentities: [
                    Self.sessionBootIdentity,
                    Self.replacementBootIdentity,
                ],
            )
            let control = AndroidCameraFakeControl()
            let toolbox = try TrailToolbox(providers: [
                AndroidEmulatorToolsProvider(
                    tools: androidEnvironmentHostTools(),
                    commandExecutor: executor,
                    cameraLocator: AndroidCameraFakeLocator(.live(
                        control: control,
                        environmentFile: AndroidEmulatorEnvironmentFile(
                            avdDirectory: FileManager.default.temporaryDirectory
                                .appendingPathComponent("trail-bootfence-tests.avd")
                        )
                    )),
                ),
            ])
            let coordinates = try LocationCoordinates(latitude: -23.55, longitude: -46.63)

            var publishedResult: LocationMutationResult?
            var observedError: TrailError?
            do {
                publishedResult = try await toolbox.setLocation(
                    coordinates,
                    using: fixture.handle.access,
                )
                Issue.record("A Location result must not be published after the boot changes")
            } catch let error as TrailError {
                observedError = error
            } catch {
                Issue.record("Expected TrailError, received \(error)")
            }

            #expect(publishedResult == nil)
            #expect(observedError?.code == .deviceChanged)
            let sets = await control.recordedGpsSets()
            #expect(sets.count == 1)
            #expect(sets.first?.latitude == -23.55)
            #expect(sets.first?.longitude == -46.63)
            await expectRetired(
                fixture,
                sessionID: staleSessionID,
                generation: staleGeneration,
            )
        }
    }

    private func expectRetired(
        _ fixture: AndroidEnvironmentSessionFixture,
        sessionID: String,
        generation: UInt64,
    ) async {
        do {
            _ = try await fixture.handle.access.ping()
            Issue.record("The invalidated Session generation must reject further access")
        } catch let error as TrailError {
            #expect(error.code == .sessionStale)
        } catch {
            Issue.record("Expected TrailError, received \(error)")
        }

        let snapshots = await fixture.runtime.sessionSnapshots()
        #expect(
            !snapshots.contains {
                $0.sessionID == sessionID
                    && $0.generation == generation
                    && $0.state == .ready
            })
    }
}
