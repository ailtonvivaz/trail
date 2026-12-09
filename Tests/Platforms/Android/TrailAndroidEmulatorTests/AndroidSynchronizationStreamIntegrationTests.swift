import Foundation
import Synchronization
import Testing
import TrailRuntime

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite(
    "Android Synchronization and Stream integration",
    .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["TRAIL_RUN_ANDROID_INTEGRATION"] == "1")
)
struct AndroidSynchronizationStreamIntegrationTests {
    private static let defaultApplicationID = "com.trail.sample.nativeandroid"
    private static let runnerApplicationID = "app.vivaz.trail.runner"
    private static let assertionAttempts = 40
    private static let commandTimeoutNanoseconds: UInt64 = 15_000_000_000

    @Test(
        "One warm Session proves Android Sync, Stream fan-out, resync, and teardown",
        .timeLimit(.minutes(5))
    )
    func synchronizationAndStreamConformance() async throws {
        let environment = ProcessInfo.processInfo.environment
        let applicationID = environment["TRAIL_ANDROID_INTEGRATION_APP"]
            .flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultApplicationID
        let testHome = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-android-sync-stream-integration-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        defer {
            if FileManager.default.fileExists(atPath: testHome.path) {
                do {
                    try FileManager.default.removeItem(at: testHome)
                } catch {
                    Issue.record("Could not remove the Android Sync/Stream integration directory: \(error)")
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
        let baselineForwards = try await Self.adbListing(
            adbPath: tools.adb.executablePath,
            arguments: ["forward", "--list"],
            serial: instance.serial,
            commands: commands
        )
        let baselineReverses = try await Self.adbListing(
            adbPath: tools.adb.executablePath,
            arguments: ["-s", instance.serial, "reverse", "--list"],
            serial: instance.serial,
            commands: commands
        )

        try await Self.openTapsProbe(
            applicationID: applicationID,
            serial: instance.serial,
            adbPath: tools.adb.executablePath,
            commands: commands
        )

        let runtime = try RuntimeCoordinator(
            daemonBootID: "android-sync-stream-integration-\(UUID().uuidString.lowercased())",
            adapters: [adapter]
        )
        var handle: SessionHandle?
        var streams: [ScreenStream] = []
        do {
            let acquired = try await runtime.openSession(
                deviceID: device.deviceID,
                owner: try SessionOwnerRequest(
                    clientKind: .test,
                    clientInstanceID: "android-sync-stream-integration",
                    operation: "conformance.android-sync-stream",
                    correlationID: "android-sync-stream-integration"
                )
            )
            handle = acquired
            _ = try await acquired.access.ping()
            let baseline = try await Self.snapshot(
                access: acquired.access,
                applicationID: applicationID,
                predicate: { $0.containsIdentifier("input.root.taps") }
            )
            let tapPoint = try Self.point(
                of: "input.taps.tap",
                in: baseline
            )

            let visualBefore = try await acquired.access.captureVisualObservation()

            for _ in 0 ..< 3 {
                let stream = try await acquired.access.openScreenStream()
                streams.append(stream)
            }
            let initialPoints = try await streams.asyncMap {
                try await Self.nextSynchronizationPoint(from: $0)
            }
            let initialEpoch = try #require(initialPoints.first?.keyframe.epoch)
            #expect(Set(initialPoints.map(\.configuration.epoch)) == [initialEpoch])
            #expect(Set(initialPoints.map(\.keyframe.epoch)) == [initialEpoch])
            #expect(initialPoints.allSatisfy { point in
                point.configuration.codec == .h264
                    && point.configuration.format == .annexB
                    && point.configuration.kind == .configuration
                    && !point.configuration.payload.isEmpty
                    && point.keyframe.codec == .h264
                    && point.keyframe.format == .annexB
                    && point.keyframe.kind == .keyframe
                    && !point.keyframe.payload.isEmpty
            })

            let settledPolicy = try InputCompletionPolicy(
                mode: .settled,
                signal: .semantic,
                applicationID: applicationID,
                timeoutMilliseconds: 10_000,
                pollIntervalMilliseconds: 50,
                quietWindowMilliseconds: 300
            )
            let settledReceipt = try await acquired.access.performInput(InputActionRequest(
                actionID: UUID().uuidString.lowercased(),
                action: .physical(.tap(point: tapPoint)),
                completion: settledPolicy
            ))
            let synchronization = try #require(settledReceipt.synchronization)
            #expect(synchronization.mode == .settled)
            #expect(synchronization.signal == .semantic)
            #expect(synchronization.terminal == .settled)
            #expect(synchronization.changed)
            #expect(synchronization.observationCount >= 2)
            #expect(synchronization.baseline?.semanticFingerprint != nil)
            #expect(synchronization.terminalSnapshot?.semanticFingerprint != nil)
            #expect(
                synchronization.baseline?.semanticFingerprint
                    != synchronization.terminalSnapshot?.semanticFingerprint
            )
            #expect(synchronization.terminalSnapshot?.containsIdentifier("input.root.taps") == true)

            let visualAfter = try await acquired.access.captureVisualObservation()
            #expect(visualAfter.reference.sessionID == visualBefore.reference.sessionID)
            #expect(visualAfter.reference.generation == visualBefore.reference.generation)
            #expect(visualAfter.capturedAtMonotonicNanoseconds > visualBefore.capturedAtMonotonicNanoseconds)
            #expect(
                visualAfter.epoch > visualBefore.epoch
                    || visualAfter.sequence > visualBefore.sequence
            )

            // The third subscriber deliberately stops reading. Repeated producer sync points keep
            // the two fast subscribers current while overflowing only the bounded slow mailbox.
            for _ in 0 ..< (ScreenStreamLimits.maximumMailboxChunks + 3) {
                streams[0].requestKeyframe()
                _ = try await Self.nextKeyframe(from: streams[0])
                _ = try await Self.nextKeyframe(from: streams[1])
            }
            streams[2].requestKeyframe()
            let recoveredSlowSubscriber = try await Self.nextSynchronizationPoint(from: streams[2])
            #expect(recoveredSlowSubscriber.configuration.epoch == recoveredSlowSubscriber.keyframe.epoch)
            #expect(recoveredSlowSubscriber.keyframe.epoch >= initialEpoch)

            if let rotated = try await Self.attemptRotationEpoch(
                access: acquired.access,
                stream: streams[0],
                initial: recoveredSlowSubscriber.keyframe,
                adbPath: tools.adb.executablePath,
                serial: instance.serial,
                commands: commands
            ) {
                #expect(rotated.configuration.epoch > recoveredSlowSubscriber.keyframe.epoch)
                #expect(rotated.keyframe.epoch == rotated.configuration.epoch)
                #expect(rotated.keyframe.geometry != recoveredSlowSubscriber.keyframe.geometry)
            } else {
                print("SKIP R6-G rotation epoch: this Emulator did not apply a deterministic user_rotation change")
            }

            for stream in streams { await stream.close() }
            streams.removeAll()
            await acquired.close()
            handle = nil

            let idle = try #require((await runtime.sessionSnapshots()).first)
            #expect(idle.refcount == 0)
            #expect(idle.owners.isEmpty)
            #expect(idle.claims.isEmpty)

            let shutdown = await runtime.shutdown()
            #expect(shutdown.cleanupFailures.isEmpty)
            #expect(await runtime.sessionSnapshots().isEmpty)
            #expect(await adapter.shutdownAdapter().isEmpty)

            try await Self.expectResourceAbsence(
                adbPath: tools.adb.executablePath,
                serial: instance.serial,
                baselineForwards: baselineForwards,
                baselineReverses: baselineReverses,
                commands: commands
            )
        } catch {
            for stream in streams { await stream.close() }
            if let handle { await handle.close() }
            _ = await runtime.shutdown()
            throw error
        }
    }
}

@Suite("R6-F Android Session connection wiring")
struct AndroidSynchronizationConnectionWiringTests {
    private static let applicationID = "app.vivaz.sync-wiring"

    @Test("Real Android connection wires Sync, stale generation, and observation shutdown")
    func synchronizationLifecycle() async throws {
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2,
            devicePhysicalOrientation: .portrait
        )
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: "sync-wiring-emulator"
        )
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .android,
            environment: .emulator,
            name: "Synchronization Wiring Emulator",
            runtime: "Android API 36",
            observedState: .started,
            bootIdentity: "sync-wiring-boot",
            sessionReadiness: .ready,
            observedMonotonicNanoseconds: 1
        )
        let raw = WiringRunnerConnection(geometry: geometry)
        let source = WiringScreenStreamSource()
        let adapter = WiringSessionAdapter(device: device, raw: raw, source: source)
        let runtime = try RuntimeCoordinator(
            daemonBootID: "android-sync-wiring-daemon",
            adapters: [adapter]
        )
        let handle = try await runtime.openSession(
            deviceID: deviceID,
            owner: try SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "android-sync-wiring",
                operation: "conformance.android-sync-wiring",
                correlationID: "android-sync-wiring"
            )
        )

        do {
        let settled = try InputCompletionPolicy(
            mode: .settled,
            signal: .semantic,
            applicationID: Self.applicationID,
            timeoutMilliseconds: 1_000,
            pollIntervalMilliseconds: 10,
            quietWindowMilliseconds: 20
        )
        let receipt = try await handle.access.performInput(InputActionRequest(
                actionID: "00000000-0000-4000-8000-000000000601",
            action: .physical(.home),
            completion: settled
        ))
        let synchronization = try #require(receipt.synchronization)
        #expect(synchronization.changed)
        #expect(synchronization.terminal == .settled)
        #expect(synchronization.terminalSnapshot?.containsText("STATE=1") == true)

        let visual = try await handle.access.captureVisualObservation()
        #expect(visual.geometry == geometry)
        #expect(visual.sequence == 1)
        #expect(source.startCount == 1)

        let baseline = try await handle.access.capturePerceptionSnapshot(
            PerceptionRequest(applicationID: Self.applicationID)
        )
        let capturesBeforeWait = await raw.perceptionCount
        let explicitWait = Task {
            try await handle.access.waitForSynchronization(SynchronizationWaitRequest(
                applicationID: Self.applicationID,
                policy: try InputCompletionPolicy(
                    mode: .change,
                    signal: .semantic,
                    applicationID: Self.applicationID,
                    timeoutMilliseconds: 1_000,
                    pollIntervalMilliseconds: 10,
                    quietWindowMilliseconds: 20
                ),
                baseline: baseline.reference
            ))
        }
        await raw.waitForPerception(after: capturesBeforeWait)
        await raw.advanceExternalState()
        let explicitResult = try await explicitWait.value
        #expect(explicitResult.changed)
        #expect(explicitResult.terminal == .changed)
        #expect(explicitResult.terminalSnapshot?.containsText("STATE=2") == true)

        await runtime.invalidateSession(
            deviceID: deviceID,
            reason: TrailError(code: .sessionStale, message: "Test generation retired.")
        )
        let staleError = await captureWiringTrailError { try await handle.access.ping() }
        #expect(staleError.code == .sessionStale)
        await handle.close()
        let runtimeShutdown = await runtime.shutdown()
        #expect(runtimeShutdown.cleanupFailures.isEmpty)
        #expect(await raw.shutdownCount == 1)
        #expect(source.stopCount == 1)
        } catch {
            await handle.close()
            _ = await runtime.shutdown()
            throw error
        }

        let blockingRaw = WiringRunnerConnection(geometry: geometry)
        let blockingSource = WiringScreenStreamSource()
        let token = GenerationToken(
            daemonBootID: "android-sync-wiring-direct",
            deviceID: deviceID,
            bootIdentity: "sync-wiring-boot",
            ordinal: 2,
            sessionID: "android-sync-wiring-direct"
        )
        let directGate = AndroidSynchronizationObservationGate()
        let direct = await makeWiringConnection(
            raw: blockingRaw,
            source: blockingSource,
            token: token,
            synchronizationGate: directGate
        )
        await blockingRaw.blockNextPerception()
        let observation = Task {
            try await direct.capturePerception(
                PerceptionRequest(applicationID: Self.applicationID)
            )
        }
        await blockingRaw.waitUntilPerceptionIsBlocked()
        observation.cancel()
        let shutdown = Task { await direct.shutdown() }
        while !(await direct.hasBegunShutdownForTesting()) { await Task.yield() }
        let gateSnapshot = await directGate.snapshot()
        #expect(gateSnapshot.isInvalidated)
        await blockingRaw.releaseBlockedPerception()
        do {
            _ = try await observation.value
            Issue.record("Cancelled Android observation unexpectedly completed.")
        } catch is CancellationError {
            // Expected: the gate retains admission until the Runner boundary actually returns.
        }
        let directShutdown = await shutdown.value
        #expect(directShutdown.resourceAbsenceProven)
        #expect(await blockingRaw.shutdownCount == 1)
        // This direct connection never opens Stream/Visual, so the lazy source is never started.
        #expect(blockingSource.stopCount == 0)
    }
}

private extension AndroidSynchronizationStreamIntegrationTests {
    struct SynchronizationPoint {
        let configuration: EncodedScreenChunk
        let keyframe: EncodedScreenChunk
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

    static func openTapsProbe(
        applicationID: String,
        serial: String,
        adbPath: String,
        commands: any AndroidCommandExecuting
    ) async throws {
        let result = try await commands.run(
            AndroidCommand(
                executable: adbPath,
                arguments: [
                    "-s", serial, "shell", "am", "start", "-W",
                    "-a", "android.intent.action.VIEW",
                    "-d", "trail-native-android://fixtures/runtime-input?case=taps",
                    applicationID,
                ],
                outputLimitBytes: 64 * 1_024
            ),
            timeoutNanoseconds: commandTimeoutNanoseconds
        )
        guard result.termination.succeeded else {
            throw TrailError(
                code: .runnerUnavailable,
                message: "Could not open the deterministic Android taps probe."
            )
        }
    }

    static func snapshot(
        access: DeviceSessionAccess,
        applicationID: String,
        predicate: (PerceptionSnapshot) -> Bool
    ) async throws -> PerceptionSnapshot {
        let request = try PerceptionRequest(applicationID: applicationID)
        for attempt in 0 ..< assertionAttempts {
            do {
                let snapshot = try await access.capturePerceptionSnapshot(request)
                if predicate(snapshot) { return snapshot }
            } catch let error as TrailError
                where error.code == .targetNotFound || error.code == .applicationNotForeground
            {
                // The deep link has one bounded foreground transition before its first snapshot.
            }
            if attempt + 1 < assertionAttempts {
                try await ContinuousClock().sleep(for: .milliseconds(50))
            }
        }
        throw TrailError(
            code: .timeout,
            message: "The Android taps probe did not become observable within its bounded deadline."
        )
    }

    static func point(
        of identifier: String,
        in snapshot: PerceptionSnapshot
    ) throws -> NormalizedPoint {
        let element = try #require(snapshot.elements.first(where: {
            $0.accessibilityIdentifier == identifier
                || $0.accessibilityIdentifier?.hasSuffix("/\(identifier)") == true
        }))
        let frame = element.frameInScreenPoints
        let viewport = snapshot.geometry.viewportInScreenPoints
        return try NormalizedPoint(
            x: min(max((frame.x + frame.width / 2 - viewport.x) / viewport.width, 0), 1),
            y: min(max((frame.y + frame.height / 2 - viewport.y) / viewport.height, 0), 1)
        )
    }

    static func nextSynchronizationPoint(
        from stream: ScreenStream,
        maximumEvents: Int = 120
    ) async throws -> SynchronizationPoint {
        var configuration: EncodedScreenChunk?
        for _ in 0 ..< maximumEvents {
            guard let event = try await stream.next() else {
                throw TrailError(code: .cancelled, message: "Android screen stream closed before H.264 sync.")
            }
            guard case let .chunk(chunk) = event else { continue }
            switch chunk.kind {
            case .configuration:
                configuration = chunk
            case .keyframe:
                if let configuration, configuration.epoch == chunk.epoch {
                    return SynchronizationPoint(configuration: configuration, keyframe: chunk)
                }
            case .delta:
                continue
            }
        }
        throw TrailError(
            code: .timeout,
            message: "Android screen stream did not emit bounded H.264 configuration plus keyframe."
        )
    }

    static func nextKeyframe(
        from stream: ScreenStream,
        maximumEvents: Int = 120
    ) async throws -> EncodedScreenChunk {
        for _ in 0 ..< maximumEvents {
            guard let event = try await stream.next() else {
                throw TrailError(code: .cancelled, message: "Android screen stream closed before keyframe.")
            }
            if case let .chunk(chunk) = event, chunk.kind == .keyframe { return chunk }
        }
        throw TrailError(code: .timeout, message: "Android screen stream did not emit a bounded keyframe.")
    }

    static func attemptRotationEpoch(
        access: DeviceSessionAccess,
        stream: ScreenStream,
        initial: EncodedScreenChunk,
        adbPath: String,
        serial: String,
        commands: any AndroidCommandExecuting
    ) async throws -> SynchronizationPoint? {
        let accelerometer = await readSetting(
            "accelerometer_rotation",
            adbPath: adbPath,
            serial: serial,
            commands: commands
        )
        let userRotation = await readSetting(
            "user_rotation",
            adbPath: adbPath,
            serial: serial,
            commands: commands
        )
        guard let accelerometer, let userRotation else { return nil }
        let nextRotation = initial.geometry.orientation == .portrait ? "1" : "0"

        do {
            try await writeSetting(
                "accelerometer_rotation",
                value: "0",
                adbPath: adbPath,
                serial: serial,
                commands: commands
            )
            try await writeSetting(
                "user_rotation",
                value: nextRotation,
                adbPath: adbPath,
                serial: serial,
                commands: commands
            )

            var changed = false
            for _ in 0 ..< 20 {
                let current = try await access.screenGeometry().geometry
                if current != initial.geometry {
                    changed = true
                    break
                }
                await Task.yield()
            }
            guard changed else {
                await restoreRotation(
                    accelerometer: accelerometer,
                    userRotation: userRotation,
                    adbPath: adbPath,
                    serial: serial,
                    commands: commands
                )
                return nil
            }

            stream.requestKeyframe()
            let point = try await nextSynchronizationPoint(from: stream)
            await restoreRotation(
                accelerometer: accelerometer,
                userRotation: userRotation,
                adbPath: adbPath,
                serial: serial,
                commands: commands
            )
            return point.keyframe.epoch > initial.epoch ? point : nil
        } catch {
            await restoreRotation(
                accelerometer: accelerometer,
                userRotation: userRotation,
                adbPath: adbPath,
                serial: serial,
                commands: commands
            )
            return nil
        }
    }

    static func readSetting(
        _ name: String,
        adbPath: String,
        serial: String,
        commands: any AndroidCommandExecuting
    ) async -> String? {
        do {
            let result = try await commands.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: ["-s", serial, "shell", "settings", "get", "system", name],
                    outputLimitBytes: 4 * 1_024
                ),
                timeoutNanoseconds: commandTimeoutNanoseconds
            )
            guard result.termination.succeeded else { return nil }
            let value = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty || value == "null" ? nil : value
        } catch {
            return nil
        }
    }

    static func writeSetting(
        _ name: String,
        value: String,
        adbPath: String,
        serial: String,
        commands: any AndroidCommandExecuting
    ) async throws {
        let result = try await commands.run(
            AndroidCommand(
                executable: adbPath,
                arguments: [
                    "-s", serial, "shell", "settings", "put", "system", name, value,
                ],
                outputLimitBytes: 4 * 1_024
            ),
            timeoutNanoseconds: commandTimeoutNanoseconds
        )
        guard result.termination.succeeded else {
            throw TrailError(code: .hostTransportUnavailable, message: "Android rotation setting failed.")
        }
    }

    static func restoreRotation(
        accelerometer: String,
        userRotation: String,
        adbPath: String,
        serial: String,
        commands: any AndroidCommandExecuting
    ) async {
        do {
            try await writeSetting(
                "user_rotation",
                value: userRotation,
                adbPath: adbPath,
                serial: serial,
                commands: commands
            )
            try await writeSetting(
                "accelerometer_rotation",
                value: accelerometer,
                adbPath: adbPath,
                serial: serial,
                commands: commands
            )
        } catch {
            print("SKIP R6-G rotation restore diagnostic: \(error)")
        }
    }

    static func adbListing(
        adbPath: String,
        arguments: [String],
        serial: String,
        commands: any AndroidCommandExecuting
    ) async throws -> Set<String> {
        let result = try await commands.run(
            AndroidCommand(
                executable: adbPath,
                arguments: arguments,
                outputLimitBytes: 256 * 1_024
            ),
            timeoutNanoseconds: commandTimeoutNanoseconds
        )
        guard result.termination.succeeded else {
            throw TrailError(code: .hostTransportUnavailable, message: "ADB resource listing failed.")
        }
        return Set(result.standardOutput.split(whereSeparator: \.isNewline).map(String.init).filter {
            arguments.first == "forward" ? $0.hasPrefix(serial + " ") : true
        })
    }

    static func expectResourceAbsence(
        adbPath: String,
        serial: String,
        baselineForwards: Set<String>,
        baselineReverses: Set<String>,
        commands: any AndroidCommandExecuting
    ) async throws {
        let process = try await commands.run(
            AndroidCommand(
                executable: adbPath,
                arguments: ["-s", serial, "shell", "pidof", runnerApplicationID],
                outputLimitBytes: 4 * 1_024
            ),
            timeoutNanoseconds: commandTimeoutNanoseconds
        )
        #expect(process.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        let forwards = try await adbListing(
            adbPath: adbPath,
            arguments: ["forward", "--list"],
            serial: serial,
            commands: commands
        )
        let reverses = try await adbListing(
            adbPath: adbPath,
            arguments: ["-s", serial, "reverse", "--list"],
            serial: serial,
            commands: commands
        )
        #expect(forwards == baselineForwards)
        #expect(reverses == baselineReverses)
    }
}

private final class WiringSessionAdapter: SessionAdapter, Sendable {
    let adapterID = "android-sync-wiring-adapter"
    let namespace = DeviceNamespace.androidEmulator

    private let device: DeviceDescriptor
    private let raw: WiringRunnerConnection
    private let source: WiringScreenStreamSource

    init(
        device: DeviceDescriptor,
        raw: WiringRunnerConnection,
        source: WiringScreenStreamSource
    ) {
        self.device = device
        self.raw = raw
        self.source = source
    }

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Unknown wiring test device.")
        }
        return device
    }

    func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        guard device.deviceID == self.device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Unknown wiring test device.")
        }
        return await makeWiringConnection(
            raw: raw,
            source: source,
            token: token,
            screenshotDeadlineNanoseconds: policy.connectionDeadlineNanoseconds
        )
    }

    func recoverSessionAbsence(for _: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}

private actor WiringRunnerConnection: AndroidRunnerSessionCapabilityConnection {
    private let geometry: ScreenGeometry
    private var semanticState = 0
    private var perceptionCaptures = 0
    private var perceptionWaiters: [(
        threshold: Int,
        continuation: CheckedContinuation<Void, Never>
    )] = []
    private var shouldBlockNextPerception = false
    private var perceptionIsBlocked = false
    private var blockedWaiters: [CheckedContinuation<Void, Never>] = []
    private var blockedRelease: CheckedContinuation<Void, Never>?
    private(set) var shutdownCount = 0

    init(geometry: ScreenGeometry) {
        self.geometry = geometry
    }

    var perceptionCount: Int { perceptionCaptures }

    func ping() async throws {}

    func screenGeometry() async throws -> ScreenGeometry { geometry }

    func capturePerception(
        _ request: PerceptionRequest
    ) async throws -> PlatformPerceptionObservation {
        perceptionCaptures += 1
        let ready = perceptionWaiters.filter { perceptionCaptures > $0.threshold }
        perceptionWaiters.removeAll { perceptionCaptures > $0.threshold }
        for waiter in ready { waiter.continuation.resume() }

        if shouldBlockNextPerception {
            shouldBlockNextPerception = false
            perceptionIsBlocked = true
            let waiters = blockedWaiters
            blockedWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            await withCheckedContinuation { continuation in
                blockedRelease = continuation
            }
            perceptionIsBlocked = false
        }

        let state = semanticState
        return PlatformPerceptionObservation(
            applicationID: request.applicationID,
            geometry: geometry,
            nodes: [
                PlatformPerceptionNode(
                    index: 0,
                    parentIndex: nil,
                    role: .application,
                    platformRole: "android.view.View",
                    accessibilityIdentifier: "sync.wiring.root",
                    label: "STATE=\(state)",
                    frameInScreenPoints: geometry.viewportInScreenPoints,
                    enabled: true
                ),
            ]
        )
    }

    func performInput(_ request: PlatformInputActionRequest) async throws -> PlatformActionResult {
        semanticState += 1
        return PlatformActionResult(
            resolution: nil,
            resolutionNanoseconds: 1,
            dispatchNanoseconds: 1
        )
    }

    func advanceExternalState() {
        semanticState += 1
    }

    func waitForPerception(after count: Int) async {
        guard perceptionCaptures <= count else { return }
        await withCheckedContinuation { continuation in
            perceptionWaiters.append((count, continuation))
        }
    }

    func blockNextPerception() {
        shouldBlockNextPerception = true
    }

    func waitUntilPerceptionIsBlocked() async {
        guard !perceptionIsBlocked else { return }
        await withCheckedContinuation { continuation in
            blockedWaiters.append(continuation)
        }
    }

    func releaseBlockedPerception() {
        blockedRelease?.resume()
        blockedRelease = nil
    }

    func shutdown() async -> SessionTeardownReport {
        shutdownCount += 1
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    func recoverAbsence() async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }
}

private final class WiringScreenStreamSource: AndroidScreenStreamSourcing, Sendable {
    private struct State {
        var geometry: ScreenGeometry?
        var onEvent: (@Sendable (AndroidScreenStreamSourceEvent) -> Void)?
        var starts = 0
        var stops = 0
        var sequence: UInt64 = 0
    }

    private let state = Mutex(State())

    var startCount: Int { state.withLock { $0.starts } }
    var stopCount: Int { state.withLock { $0.stops } }

    func start(
        declaredGeometry: ScreenGeometry,
        onEvent: @escaping @Sendable (AndroidScreenStreamSourceEvent) -> Void,
        onTerminal _: @escaping @Sendable (TrailError) -> Void
    ) throws {
        state.withLock { state in
            state.geometry = declaredGeometry
            state.onEvent = onEvent
            state.starts += 1
        }
    }

    func requestKeyframe() {}

    func requestVisualSample() {
        let emission = state.withLock { state -> (
            geometry: ScreenGeometry,
            sequence: UInt64,
            callback: @Sendable (AndroidScreenStreamSourceEvent) -> Void
        )? in
            guard let geometry = state.geometry, let callback = state.onEvent else { return nil }
            state.sequence += 1
            return (geometry, state.sequence, callback)
        }
        guard let emission else { return }
        emission.callback(.visual(AndroidScreenStreamVisualFrame(
            capturedAtMonotonicNanoseconds: emission.sequence,
            geometry: emission.geometry,
            luma: Data(
                repeating: UInt8(truncatingIfNeeded: emission.sequence),
                count: VisualObservationLimits.sampleByteCount
            )
        )))
    }

    func stop() async -> SessionTeardownReport {
        state.withLock { state in
            state.stops += 1
            state.onEvent = nil
            state.geometry = nil
        }
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    func recoverAbsence(guestSerial _: String?) async -> SessionTeardownReport {
        state.withLock { state in
            state.onEvent = nil
            state.geometry = nil
        }
        return SessionTeardownReport(resourceAbsenceProven: true)
    }
}

private struct WiringADBExecutor: AndroidCommandExecuting {
    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> AndroidCommandResult {
        AndroidCommandResult(
            termination: command.arguments.contains("pidof") ? .exited(1) : .exited(0),
            standardOutput: "",
            standardError: ""
        )
    }
}

private struct WiringApplicationContextEventStreamOpener:
    AndroidApplicationContextEventStreamOpening
{
    func open(_: AndroidCommand) -> AndroidApplicationContextEventStream {
        let pair = AndroidApplicationContextLineStream.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        return AndroidApplicationContextEventStream(lines: pair.stream) {
            pair.continuation.finish()
        }
    }
}

private func makeWiringConnection(
    raw: WiringRunnerConnection,
    source: WiringScreenStreamSource,
    token: GenerationToken,
    screenshotDeadlineNanoseconds: UInt64 = 1_000_000_000,
    synchronizationGate: AndroidSynchronizationObservationGate =
        AndroidSynchronizationObservationGate()
) async -> AndroidEmulatorSessionConnection {
    let hub = AndroidScreenStreamHub(source: source)
    let cleanup = AndroidRunnerSessionCleanup(
        adbPath: "adb",
        serial: "emulator-sync-wiring",
        token: token,
        processSupervisor: AndroidRunnerProcessSupervisor(
            commandExecutor: WiringADBExecutor()
        ),
        state: AndroidRunnerGenerationState(deviceKind: "Android Emulator"),
        timeoutNanoseconds: 1_000_000_000
    )
    let attachedConnection = await cleanup.attachConnection(raw)
    let attachedHub = await cleanup.attachStreamHub(hub)
    precondition(attachedConnection && attachedHub, "Wiring cleanup ownership must be unique.")
    return AndroidEmulatorSessionConnection(
        connection: raw,
        cleanup: cleanup,
        screenshotCapturer: AndroidScreenshotCapturer(),
        adbPath: "adb",
        serial: "emulator-sync-wiring",
        screenshotDeadlineNanoseconds: screenshotDeadlineNanoseconds,
        streamHub: hub,
        synchronizationGate: synchronizationGate,
        applicationContextProvider: AndroidApplicationContextProvider(
            serial: "emulator-sync-wiring",
            adbPath: "adb",
            commandExecutor: WiringADBExecutor(),
            eventStreamOpener: WiringApplicationContextEventStreamOpener(),
            generation: token.ordinal
        )
    )
}

private func captureWiringTrailError<Result: Sendable>(
    _ operation: () async throws -> Result
) async -> TrailError {
    do {
        _ = try await operation()
        Issue.record("The stale Android generation unexpectedly accepted an operation.")
        return TrailError(code: .internal, message: "Expected a stale generation error.")
    } catch let error as TrailError {
        return error
    } catch {
        Issue.record("Expected TrailError from stale Android generation, got \(type(of: error)).")
        return TrailError(code: .internal, message: "Unexpected stale generation error type.")
    }
}

private extension PerceptionSnapshot {
    func containsText(_ expected: String) -> Bool {
        elements.contains { element in
            [element.label, element.title, element.value, element.placeholder]
                .compactMap { $0 }
                .contains(where: { $0.contains(expected) })
        }
    }

    func containsIdentifier(_ expected: String) -> Bool {
        elements.contains { element in
            element.accessibilityIdentifier == expected
                || element.accessibilityIdentifier?.hasSuffix("/\(expected)") == true
        }
    }
}

private extension Array {
    func asyncMap<ElementOfResult>(
        _ transform: (Element) async throws -> ElementOfResult
    ) async rethrows -> [ElementOfResult] {
        var results: [ElementOfResult] = []
        results.reserveCapacity(count)
        for element in self {
            results.append(try await transform(element))
        }
        return results
    }
}
