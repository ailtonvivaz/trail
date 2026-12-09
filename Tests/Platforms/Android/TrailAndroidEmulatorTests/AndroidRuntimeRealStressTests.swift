import Foundation
import Testing

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared
@testable import TrailRuntime

@Suite(
    "Android Runtime real stress",
    .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["TRAIL_RUN_ANDROID_INTEGRATION"] == "1")
)
struct AndroidRuntimeRealStressTests {
    private static let cycleCount = 30
    private static let commandTimeoutNanoseconds: UInt64 = 15_000_000_000
    private static let sessionDrainTimeout: Duration = .seconds(15)

    @Test(
        "thirty real generations drain Session and Android resources",
        .timeLimit(.minutes(12))
    )
    func thirtyRealGenerationsDrainResources() async throws {
        let environment = ProcessInfo.processInfo.environment
        let testHome = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-android-real-stress-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        defer {
            if FileManager.default.fileExists(atPath: testHome.path) {
                do {
                    try FileManager.default.removeItem(at: testHome)
                } catch {
                    Issue.record("Could not remove the Android real-stress directory: \(error)")
                }
            }
        }

        let defaults = AndroidEmulatorConfiguration.developmentDefault(environment: [:])
        let configuration = AndroidEmulatorConfiguration(
            dataDirectory: testHome,
            developmentArtifactDirectory: defaults.developmentArtifactDirectory,
            packagedArtifactDirectory: defaults.packagedArtifactDirectory,
            guestPort: defaults.guestPort
        )
        let tools = try AndroidHostToolResolver().resolve()
        let commands = AndroidSubprocessCommandExecutor()
        let adapter = AndroidEmulatorAdapter(
            tools: tools,
            configuration: configuration,
            commandExecutor: commands
        )
        let ready = try await adapter.discoverDevices().filter {
            $0.observedState == .started && $0.sessionReadiness == .ready
        }
        let device = try Self.selectDevice(ready, environment: environment)
        let instance = try await AndroidEmulatorInstanceResolver(
            adbPath: tools.adb.executablePath,
            executor: commands
        ).resolve(device.deviceID, expectedBootIdentity: device.bootIdentity)
        let baseline = try await Self.resourceSnapshot(
            adbPath: tools.adb.executablePath,
            serial: instance.serial,
            commands: commands
        )

        let runtime = try RuntimeCoordinator(
            daemonBootID: "android-real-stress-\(UUID().uuidString.lowercased())",
            adapters: [adapter]
        )
        var activeHandle: SessionHandle?
        var generations: [UInt64] = []
        var sessionIDs: [String] = []

        do {
            for cycle in 0 ..< Self.cycleCount {
                let handle = try await runtime.openSession(
                    deviceID: device.deviceID,
                    owner: try SessionOwnerRequest(
                        clientKind: .test,
                        clientInstanceID: "android-real-stress-\(cycle)",
                        operation: "hardening.android-real-stress",
                        correlationID: "android-real-stress-\(cycle)"
                    )
                )
                activeHandle = handle
                _ = try await handle.access.ping()

                if let previousGeneration = generations.last {
                    #expect(handle.access.generation > previousGeneration)
                    #expect(handle.access.sessionID != sessionIDs.last)
                }
                generations.append(handle.access.generation)
                sessionIDs.append(handle.access.sessionID)

                await handle.close()
                activeHandle = nil
                let idle = try #require((await runtime.sessionSnapshots()).first)
                #expect(idle.refcount == 0)
                #expect(idle.owners.isEmpty)
                #expect(idle.claims.isEmpty)

                await runtime.invalidateSession(
                    deviceID: device.deviceID,
                    reason: TrailError(
                        code: .deviceChanged,
                        message: "The Android real-stress cycle retired its generation."
                    )
                )
                try await Self.waitForSessionAbsence(runtime)
                let drained = try await Self.resourceSnapshot(
                    adbPath: tools.adb.executablePath,
                    serial: instance.serial,
                    commands: commands
                )
                try #require(
                    drained == baseline,
                    "Android Session/Runner resources did not return to baseline after cycle \(cycle + 1)"
                )
            }

            #expect(generations.count == Self.cycleCount)
            #expect(Set(generations).count == Self.cycleCount)
            #expect(Set(sessionIDs).count == Self.cycleCount)

            let shutdown = await runtime.shutdown()
            #expect(shutdown.cleanupFailures.isEmpty)
            #expect(await runtime.sessionSnapshots().isEmpty)

            let final = try await Self.resourceSnapshot(
                adbPath: tools.adb.executablePath,
                serial: instance.serial,
                commands: commands
            )
            #expect(final == baseline)
        } catch {
            if let activeHandle { await activeHandle.close() }
            _ = await runtime.shutdown()
            throw error
        }
    }
}

private extension AndroidRuntimeRealStressTests {
    struct AndroidResourceSnapshot: Equatable, Sendable {
        let runnerPIDs: Set<String>
        let forwards: Set<String>
    }

    static func waitForSessionAbsence(_ runtime: RuntimeCoordinator) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: sessionDrainTimeout)
        repeat {
            if await runtime.sessionSnapshots().isEmpty { return }
            try await clock.sleep(for: .milliseconds(25))
        } while clock.now < deadline

        throw TrailError(
            code: .timeout,
            message: "The Android real-stress generation did not drain before its deadline."
        )
    }

    static func selectDevice(
        _ ready: [DeviceDescriptor],
        environment: [String: String]
    ) throws -> DeviceDescriptor {
        if let explicit = environment["TRAIL_ANDROID_INTEGRATION_DEVICE"],
           let explicitID = DeviceID(rawValue: explicit)
        {
            return try #require(ready.first(where: { $0.deviceID == explicitID }))
        }
        #expect(
            ready.count == 1,
            "Set TRAIL_ANDROID_INTEGRATION_DEVICE when multiple Android Emulators are ready"
        )
        return try #require(ready.first)
    }

    static func resourceSnapshot(
        adbPath: String,
        serial: String,
        commands: any AndroidCommandExecuting
    ) async throws -> AndroidResourceSnapshot {
        async let runnerPIDs = commandLines(
            adbPath: adbPath,
            arguments: ["-s", serial, "shell", "pidof", "app.vivaz.trail.runner"],
            commands: commands,
            acceptsExitOne: true
        )
        async let forwards = commandLines(
            adbPath: adbPath,
            arguments: ["forward", "--list"],
            commands: commands,
            filter: { $0.hasPrefix(serial + " ") }
        )
        return try await AndroidResourceSnapshot(
            runnerPIDs: runnerPIDs,
            forwards: forwards
        )
    }

    static func commandLines(
        adbPath: String,
        arguments: [String],
        commands: any AndroidCommandExecuting,
        acceptsExitOne: Bool = false,
        filter: @Sendable (String) -> Bool = { _ in true }
    ) async throws -> Set<String> {
        let result = try await commands.run(
            AndroidCommand(
                executable: adbPath,
                arguments: arguments,
                outputLimitBytes: 2 * 1_024 * 1_024
            ),
            timeoutNanoseconds: commandTimeoutNanoseconds
        )
        guard result.termination.succeeded || (acceptsExitOne && result.termination == .exited(1)) else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "An Android real-stress resource probe failed."
            )
        }
        return Set(
            result.standardOutput
                .split(whereSeparator: \.isNewline)
                .map(String.init)
                .filter(filter)
        )
    }
}
