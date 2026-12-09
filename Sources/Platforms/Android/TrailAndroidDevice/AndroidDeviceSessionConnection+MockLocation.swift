import Foundation
import TrailAndroidShared
import TrailRuntime

/// What a Tool needs from the physical Android Session to simulate its location: the shell's
/// own mock-location app op plus test providers for the framework providers, and the Runner's mock
/// mode of the Play Services fused provider, which Google Maps and most apps read (S-A2d).
package protocol AndroidMockLocationConnection: DeviceSessionConnection {
    /// Reads what the device has before Trail touches it.
    func mockLocationOriginal() async throws -> AndroidMockLocationRestore
    /// First call: enable script + feeder; later calls: the feeder moves.
    func simulateLocation(latitude: Double, longitude: Double) async throws
    /// Stops the feeder and runs the restore script for what this Session changed. `true` when it
    /// put the device back (the app op and test providers confirmed); `false` when this Session had
    /// no simulation to undo, so a ledger entry of an earlier change is not settled by this call.
    @discardableResult
    func clearSimulatedLocation() async throws -> Bool
}

extension AndroidDeviceSessionConnection: AndroidMockLocationConnection {
    func mockLocationOriginal() async throws -> AndroidMockLocationRestore {
        try await admittedHere {
            // Once simulating, the device reads "allow": the true original is the one taken first.
            if let active = self.mockLocation { return active.original }
            guard let mode = try await self.readMockLocationMode() else {
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "Could not read the Android mock location setting.",
                    retryable: true
                )
            }
            let original = AndroidMockLocationRestore(appOpMode: mode, providers: AndroidMockLocation.providers)
            self.mockLocationRead = original
            return original
        }
    }

    func simulateLocation(latitude: Double, longitude: Double) async throws {
        try await admittedHere(requiringUnlocked: "simulateLocation") {
            if let active = self.mockLocation {
                // `start` is idempotent and also restarts a loop that gave up after repeated failures.
                await active.feeder.start(latitude: latitude, longitude: longitude)
                await self.setFusedMock(latitude: latitude, longitude: longitude)
                return
            }
            // Read by `mockLocationOriginal()` (the Tool records it before this call); read here only
            // when a caller skipped it.
            let read: AndroidMockLocationRestore
            if let kept = self.mockLocationRead {
                read = kept
            } else if let mode = try await self.readMockLocationMode() {
                read = AndroidMockLocationRestore(appOpMode: mode, providers: AndroidMockLocation.providers)
            } else {
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "Could not read the Android mock location setting.",
                    retryable: true
                )
            }
            let output = try await self.shellRunner.run(
                adbSerial: self.serial,
                command: AndroidMockLocation.enableScript(latitude: latitude, longitude: longitude),
                timeoutNanoseconds: self.operationTimeoutNanoseconds
            )
            let result = AndroidMockLocation.parseEnable(output)
            // The refused states are real and silent on the device (S-A2b): `add-test-provider` rc
            // and the app op are the only evidence, so check both before claiming success.
            guard result.addedProviders.contains("gps"), result.fedProviders.contains("gps") else {
                await self.undoRefusedEnable(read, added: result.addedProviders)
                throw Self.mockLocationRefused(gate: "mock_location_provider")
            }
            guard result.appOpMode == "allow" else {
                await self.undoRefusedEnable(read, added: result.addedProviders)
                throw Self.mockLocationRefused(gate: "mock_location_appop")
            }
            let shellRunner = self.shellRunner
            let serial = self.serial
            let timeout = self.operationTimeoutNanoseconds
            let feeder = AndroidMockLocationFeeder(
                shell: { script in
                    try await shellRunner.run(adbSerial: serial, command: script, timeoutNanoseconds: timeout)
                },
                intervalNanoseconds: AndroidMockLocationFeeder.standardIntervalNanoseconds,
                clock: self.clock
            )
            self.mockLocation = (
                feeder,
                AndroidMockLocationRestore(appOpMode: read.appOpMode, providers: result.addedProviders)
            )
            await feeder.start(latitude: latitude, longitude: longitude)
            await self.setFusedMock(latitude: latitude, longitude: longitude)
        }
    }

    @discardableResult
    func clearSimulatedLocation() async throws -> Bool {
        try await admittedHere {
            guard let active = self.mockLocation else { return false }
            await active.feeder.stop()
            await self.clearFusedMock()
            try await self.runRestore(active.original)
            self.mockLocation = nil
            self.mockLocationRead = nil
            return true
        }
    }

    /// Undoes a simulated location. Called by `restore(_:)`, which the Runtime runs at the end
    /// of the Session, at the next acquisition after a lost connection, and when the daemon stops.
    func restoreMockLocation(_ entry: DeviceRestoreEntry) async throws {
        let original = try JSONDecoder().decode(AndroidMockLocationRestore.self, from: entry.original)
        if let active = mockLocation {
            await active.feeder.stop()
        }
        await clearFusedMock()
        try await runRestore(original)
        mockLocation = nil
        mockLocationRead = nil
    }

    // MARK: Helpers

    /// The fused provider's mock mode, through the Runner. Best effort: without Play Services or a
    /// Runner the framework providers still carry the place (apps that read the fused provider may
    /// then alternate with the real one). Coordinates are never logged.
    private func setFusedMock(latitude: Double, longitude: Double) async {
        do {
            guard let runner = try runner(for: "location") as? any AndroidRunnerFusedMockLocationConnection else {
                AndroidLog.runner.debug("android_fused_mock_unavailable reason=runner_without_fused_mock")
                return
            }
            let result = try await runner.setFusedMockLocation(latitude: latitude, longitude: longitude)
            switch (result.active, result.reason) {
            case (true, _):
                break
            case (false, "play_services_unavailable"?):
                AndroidLog.runner.debug("android_fused_mock_inactive reason=play_services_unavailable")
            case (false, "mock_mode_refused"?):
                AndroidLog.runner.debug("android_fused_mock_inactive reason=mock_mode_refused")
            case (false, _):
                AndroidLog.runner.debug("android_fused_mock_inactive reason=unknown")
            }
        } catch {
            AndroidLog.runner.debug("android_fused_mock_set_failed error=\(error: error)")
        }
    }

    /// Best effort: the Runner also leaves mock mode when its connection closes.
    private func clearFusedMock() async {
        do {
            guard let runner = try runner(for: "location") as? any AndroidRunnerFusedMockLocationConnection else {
                return
            }
            _ = try await runner.clearFusedMockLocation()
        } catch {
            AndroidLog.runner.debug("android_fused_mock_clear_failed error=\(error: error)")
        }
    }

    /// `admitted` runs its body in a `@Sendable` closure, which cannot mutate `mockLocation`; this
    /// keeps the same admission rules with a body isolated to the actor.
    private func admittedHere<Value: Sendable>(
        requiringUnlocked capability: String? = nil,
        _ operation: () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        if let capability, deviceLockState() != .unlocked { throw lockedError(capability: capability) }
        return try await reportingDisconnection(operation)
    }

    private func readMockLocationMode() async throws -> String? {
        let output = try await shellRunner.run(
            adbSerial: serial,
            command: AndroidMockLocation.readAppOpScript,
            timeoutNanoseconds: operationTimeoutNanoseconds
        )
        return AndroidMockLocation.parseAppOpMode(output)
    }

    private func runRestore(_ original: AndroidMockLocationRestore) async throws {
        let output = try await shellRunner.run(
            adbSerial: serial,
            command: AndroidMockLocation.restoreScript(original),
            timeoutNanoseconds: operationTimeoutNanoseconds
        )
        let parts = output.components(separatedBy: AndroidMockLocation.appOpMarker)
        let mode = parts.count > 1 ? AndroidMockLocation.parseAppOpMode(parts[1]) : nil
        guard mode == original.appOpMode else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Android did not restore the mock location setting.",
                retryable: true
            )
        }
    }

    /// A refused enable still changed the device (the app op, maybe a provider): put it back now
    /// rather than leave it to the end of the Session. Best effort; the ledger entry covers a failure.
    private func undoRefusedEnable(_ original: AndroidMockLocationRestore, added: [String]) async {
        do {
            try await runRestore(AndroidMockLocationRestore(appOpMode: original.appOpMode, providers: added))
        } catch {
            AndroidLog.runner.debug("android_mock_location_undo_pending error=\(error: error)")
        }
    }

    private static func mockLocationRefused(gate: String) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "Android refused the simulated location.",
            details: [
                .init(key: "reason", value: "blocked_by_oem"),
                .init(key: "gate", value: gate),
            ]
        )
    }
}
