import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite("Android Emulator device provider")
struct AndroidEmulatorDeviceProviderTests {
    @Test("Provider discovers and resolves the same canonical Android device")
    func discoversAndResolves() async throws {
        let provider = AndroidEmulatorAdapter(
            tools: Self.tools,
            commandExecutor: ProviderCommandExecutor(),
            avdIsInstalled: { _, _ in true },
            clock: FixedClock(value: 99)
        )

        let devices = try await provider.discoverDevices()
        let device = try #require(devices.first)
        #expect(devices.count == 1)
        #expect(device.deviceID.rawValue == "android-emulator:Pixel_API_36")
        #expect(device.bootIdentity == "12345678-1234-4234-8234-123456789abc")
        #expect(device.sessionReadiness == .ready)
        #expect(device.observedMonotonicNanoseconds == 99)

        let resolved = try await provider.resolveDevice(device.deviceID)
        #expect(resolved == device)
    }

    @Test("Host readiness reports a usable Android provider without starting a Session")
    func hostReadinessIsReady() async throws {
        let executor = ProviderCommandExecutor()
        let provider = AndroidEmulatorAdapter(
            tools: Self.tools,
            commandExecutor: executor,
            avdIsInstalled: { _, _ in true },
            clock: FixedClock(value: 99)
        )

        let probe = try await provider.probeHostReadiness()

        #expect(probe.adapterID == "android-emulator")
        #expect(probe.platform == .android)
        #expect(probe.status == .ready)
        #expect(probe.availableDeviceCount == 1)
        #expect(probe.diagnostic == nil)
        #expect(probe.toolchain?.selection == "explicit_override")
    }

    @Test("Host readiness derives Android SDK root and source in toolchain evidence")
    func hostReadinessReportsAndroidSDKToolchain() async throws {
        let sdkTools = AndroidHostToolResolution(
            adb: AndroidResolvedHostTool(
                tool: .adb,
                executablePath: "/Users/dev/Library/Android/sdk/platform-tools/adb",
                source: .androidHome,
                searchAttempts: []
            ),
            emulator: AndroidResolvedHostTool(
                tool: .emulator,
                executablePath: "/Users/dev/Library/Android/sdk/emulator/emulator",
                source: .androidHome,
                searchAttempts: []
            )
        )
        let provider = AndroidEmulatorAdapter(
            tools: sdkTools,
            commandExecutor: ProviderCommandExecutor(),
            avdIsInstalled: { _, _ in true },
            clock: FixedClock(value: 99)
        )

        let probe = try await provider.probeHostReadiness()

        #expect(probe.toolchain?.selection == "android_home")
        #expect(probe.toolchain?.path == "/Users/dev/Library/Android/sdk")
        #expect(probe.toolchain?.version == "detected")
    }

    @Test("Provider rejects another namespace before running discovery")
    func rejectsAnotherNamespace() async throws {
        let executor = ProviderCommandExecutor()
        let provider = AndroidEmulatorAdapter(
            tools: Self.tools,
            commandExecutor: executor,
            avdIsInstalled: { _, _ in true },
            clock: FixedClock(value: 1)
        )

        do {
            _ = try await provider.resolveDevice(
                DeviceID(namespace: .iOSSimulator, nativeIdentifier: "not-android")
            )
            Issue.record("Expected another namespace to be rejected")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotFound)
        }
        #expect(await executor.callCount == 0)
    }

    @Test("Missing Android SDK is reported lazily without preventing adapter construction")
    func missingSDKIsLazy() async {
        let provider = AndroidEmulatorAdapter(
            environment: AndroidHostEnvironment(variables: [:], platform: .posix)
        )

        do {
            _ = try await provider.discoverDevices()
            Issue.record("Expected missing Android SDK tooling to be reported.")
        } catch let error as TrailError {
            #expect(error.code == .hostTransportUnavailable)
            #expect(error.retryable)
        } catch {
            Issue.record("Expected a TrailError, received \(type(of: error)).")
        }
    }

    @Test("A host without any Android SDK reports the optional platform as not configured")
    func hostReadinessReportsAbsentSDKAsNotConfigured() async throws {
        let provider = AndroidEmulatorAdapter(
            environment: AndroidHostEnvironment(variables: [:], platform: .posix)
        )

        let probe = try await provider.probeHostReadiness()

        #expect(probe.status == .notConfigured)
        #expect(probe.availableDeviceCount == 0)
        #expect(probe.setupReason == .androidSDKNotFound)
        #expect(probe.diagnostic?.code == "host_platform_not_configured")
        #expect(await provider.hostPlatformConfiguration() != .configured)
    }

    @Test("A broken explicit adb override stays an unavailable, typed host-tool failure")
    func hostReadinessPreservesBrokenOverrideDiagnostic() async throws {
        let provider = AndroidEmulatorAdapter(
            overrides: AndroidHostToolOverrides(adbPath: "/missing/trail-test-adb"),
            environment: AndroidHostEnvironment(variables: [:], platform: .posix)
        )

        let probe = try await provider.probeHostReadiness()

        #expect(probe.status == .unavailable)
        #expect(probe.diagnostic?.code == "android_host_tool_override_unavailable")
        #expect(await provider.hostPlatformConfiguration() == .configured)
    }

    @Test("A stopped AVD is launched and returned after common discovery reports readiness")
    func startsStoppedAVD() async throws {
        let executor = StartProviderCommandExecutor(initiallyStopped: true)
        let launcher = RecordingEmulatorLauncher()
        let root = URL(fileURLWithPath: "/tmp/trail-android-start-test")
        let provider = AndroidEmulatorAdapter(
            tools: Self.tools,
            configuration: AndroidEmulatorConfiguration(
                dataDirectory: root,
                developmentArtifactDirectory: root,
                packagedArtifactDirectory: root,
                bootTimeoutNanoseconds: 1_000_000_000,
                bootPollIntervalNanoseconds: 1
            ),
            commandExecutor: executor,
            emulatorLauncher: launcher,
            avdIsInstalled: { _, _ in true }
        )
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: "Pixel_API_36"
        )

        let result = try await provider.startDevice(deviceID)

        #expect(!result.alreadyStarted)
        #expect(result.device.observedState == .started)
        #expect(result.device.sessionReadiness == .ready)
        #expect(await launcher.calls() == ["emulator|Pixel_API_36"])
    }

    @Test("A start never saves the quickboot snapshot: only the stop does")
    func startDoesNotSaveSnapshot() async throws {
        let root = URL(fileURLWithPath: "/tmp/trail-android-snapshot-test")
        func provider(
            _ executor: StartProviderCommandExecutor,
            _ launcher: RecordingEmulatorLauncher
        ) -> AndroidEmulatorAdapter {
            AndroidEmulatorAdapter(
                tools: Self.tools,
                configuration: AndroidEmulatorConfiguration(
                    dataDirectory: root,
                    developmentArtifactDirectory: root,
                    packagedArtifactDirectory: root,
                    bootTimeoutNanoseconds: 1_000_000_000,
                    bootPollIntervalNanoseconds: 1
                ),
                commandExecutor: executor,
                emulatorLauncher: launcher,
                avdIsInstalled: { _, _ in true }
            )
        }
        let deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_API_36")

        for launcher in [
            RecordingEmulatorLauncher(bootMode: .cold),
            RecordingEmulatorLauncher(bootMode: .snapshot, restored: true),
            RecordingEmulatorLauncher(bootMode: .snapshot, restored: false),
        ] {
            let executor = StartProviderCommandExecutor(initiallyStopped: true)
            _ = try await provider(executor, launcher).startDevice(deviceID)
            #expect(await executor.snapshotSaves == 0)
        }

        let forcedLauncher = RecordingEmulatorLauncher(bootMode: .snapshot)
        _ = try await provider(StartProviderCommandExecutor(initiallyStopped: true), forcedLauncher)
            .startDevice(deviceID, coldBoot: true)
        #expect(await forcedLauncher.calls() == ["emulator|Pixel_API_36|cold"])
    }

    @Test("Start waits for the launcher to be the resumed activity before returning")
    func startWaitsForLauncher() async throws {
        let executor = StartProviderCommandExecutor(
            initiallyStopped: true,
            resumedPackages: ["com.android.systemui", "com.android.systemui", "com.example.launcher"]
        )
        let root = URL(fileURLWithPath: "/tmp/trail-android-settle-test")
        let provider = AndroidEmulatorAdapter(
            tools: Self.tools,
            configuration: AndroidEmulatorConfiguration(
                dataDirectory: root,
                developmentArtifactDirectory: root,
                packagedArtifactDirectory: root,
                bootTimeoutNanoseconds: 5_000_000_000,
                bootPollIntervalNanoseconds: 1
            ),
            commandExecutor: executor,
            emulatorLauncher: RecordingEmulatorLauncher(),
            avdIsInstalled: { _, _ in true }
        )
        let deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_API_36")

        let result = try await provider.startDevice(deviceID)

        #expect(result.device.sessionReadiness == .ready)
        #expect(await executor.resumedReads == 3)
    }

    @Test("An already running AVD is idempotent and is never relaunched")
    func startedAVDIsIdempotent() async throws {
        let launcher = RecordingEmulatorLauncher()
        let provider = AndroidEmulatorAdapter(
            tools: Self.tools,
            commandExecutor: ProviderCommandExecutor(),
            emulatorLauncher: launcher,
            avdIsInstalled: { _, _ in true },
            clock: FixedClock(value: 99)
        )
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: "Pixel_API_36"
        )

        let result = try await provider.startDevice(deviceID)

        #expect(result.alreadyStarted)
        #expect(await launcher.calls().isEmpty)
    }

    @Test("A cold boot asked of a running AVD is refused instead of reported as started")
    func coldBootOfRunningAVDIsRefused() async throws {
        let launcher = RecordingEmulatorLauncher()
        let provider = AndroidEmulatorAdapter(
            tools: Self.tools,
            commandExecutor: ProviderCommandExecutor(),
            emulatorLauncher: launcher,
            avdIsInstalled: { _, _ in true },
            clock: FixedClock(value: 99)
        )
        let deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_API_36")

        await #expect(throws: TrailError.self) {
            _ = try await provider.startDevice(deviceID, coldBoot: true)
        }
        #expect(await launcher.calls().isEmpty)
    }

    @Test("Stopping a ready guest saves the quickboot snapshot before killing it; a booting one does not")
    func stopSavesSnapshotFirst() async throws {
        let root = URL(fileURLWithPath: "/tmp/trail-android-stop-save-test")
        func stopped(bootComplete: Bool) async throws -> [[String]] {
            let executor = StopProviderCommandExecutor(bootComplete: bootComplete)
            let provider = AndroidEmulatorAdapter(
                tools: Self.tools,
                configuration: AndroidEmulatorConfiguration(
                    dataDirectory: root,
                    developmentArtifactDirectory: root,
                    packagedArtifactDirectory: root,
                    stopPollIntervalNanoseconds: 1
                ),
                commandExecutor: executor,
                avdIsInstalled: { _, _ in true },
                clock: FixedClock(value: 99)
            )
            let deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_API_36")
            _ = try await provider.stopDevice(deviceID)
            return await executor.arguments()
        }
        let save = ["-s", "emulator-5554", "emu", "avd", "snapshot", "save", AndroidEmulatorQuickbootSnapshot.name]
        let kill = ["-s", "emulator-5554", "emu", "kill"]

        let ready = try await stopped(bootComplete: true)
        let savedAt = try #require(ready.firstIndex(of: save))
        #expect(savedAt < (try #require(ready.firstIndex(of: kill))))

        let booting = try await stopped(bootComplete: false)
        #expect(!booting.contains(save))
        #expect(booting.contains(kill))
    }

    @Test("Device stop resolves a transitioning AVD serial, kills it, and confirms shutdown")
    func deviceStopKillsTransitioningAVD() async throws {
        let executor = StopProviderCommandExecutor(bootComplete: false)
        let root = URL(fileURLWithPath: "/tmp/trail-android-stop-test")
        let provider = AndroidEmulatorAdapter(
            tools: Self.tools,
            configuration: AndroidEmulatorConfiguration(
                dataDirectory: root,
                developmentArtifactDirectory: root,
                packagedArtifactDirectory: root,
                stopPollIntervalNanoseconds: 1
            ),
            commandExecutor: executor,
            avdIsInstalled: { _, _ in true },
            clock: FixedClock(value: 99)
        )
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: "Pixel_API_36"
        )

        let result = try await provider.stopDevice(deviceID)

        #expect(!result.alreadyStopped)
        #expect(result.device.observedState == .stopped)
        #expect(await executor.arguments().contains([
            "-s", "emulator-5554", "emu", "kill",
        ]))
    }

    @Test("A shutdown command refused while the emulator goes off counts as stopped")
    func refusedKillOfAnEmulatorGoingDownIsStopped() async throws {
        let (result, kills) = try await stopWith(kills: [.failsWhileGoingDown])
        #expect(result.device.observedState == .stopped)
        #expect(kills == 1)
    }

    @Test("A shutdown command that fails once is retried once")
    func failedKillIsRetriedOnce() async throws {
        let (result, kills) = try await stopWith(kills: [.failsAndStays, .works])
        #expect(result.device.observedState == .stopped)
        #expect(kills == 2)
    }

    @Test("A shutdown command that keeps failing reports adb's exit status")
    func twiceFailedKillReportsStatus() async throws {
        do {
            _ = try await stopWith(kills: [.failsAndStays, .failsAndStays])
            Issue.record("Two failed shutdown commands must fail the stop")
        } catch let error as TrailError {
            #expect(error.code == .hostTransportUnavailable)
            #expect(error.details.contains(.init(key: "adbStatus", value: "exited 1")))
        }
    }

    private func stopWith(
        kills: [StopProviderCommandExecutor.Kill]
    ) async throws -> (DeviceStopResult, Int) {
        // A guest that finished booting reads as started, not as changing: a kill that keeps failing is then reported.
        let executor = StopProviderCommandExecutor(bootComplete: true, kills: kills)
        let root = URL(fileURLWithPath: "/tmp/trail-android-stop-retry-test")
        let provider = AndroidEmulatorAdapter(
            tools: Self.tools,
            configuration: AndroidEmulatorConfiguration(
                dataDirectory: root,
                developmentArtifactDirectory: root,
                packagedArtifactDirectory: root,
                stopPollIntervalNanoseconds: 1
            ),
            commandExecutor: executor,
            avdIsInstalled: { _, _ in true },
            clock: FixedClock(value: 99)
        )
        let deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_API_36")
        let result = try await provider.stopDevice(deviceID)
        let count = await executor.arguments().filter { $0 == ["-s", "emulator-5554", "emu", "kill"] }.count
        return (result, count)
    }

    @Test("Restart reboots the guest in place and waits for a new completed boot")
    func restartRebootsGuestAndWaitsForNewBoot() async throws {
        let executor = RebootProviderCommandExecutor()
        let launcher = RecordingEmulatorLauncher()
        let root = URL(fileURLWithPath: "/tmp/trail-android-restart-test")
        let provider = AndroidEmulatorAdapter(
            tools: Self.tools,
            configuration: AndroidEmulatorConfiguration(
                dataDirectory: root,
                developmentArtifactDirectory: root,
                packagedArtifactDirectory: root,
                bootTimeoutNanoseconds: 1_000_000_000,
                bootPollIntervalNanoseconds: 1
            ),
            commandExecutor: executor,
            emulatorLauncher: launcher,
            avdIsInstalled: { _, _ in true },
            clock: FixedClock(value: 99)
        )
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: "Pixel_API_36"
        )

        let result = try await provider.restartDevice(deviceID)

        #expect(!result.wasStopped)
        #expect(result.device.observedState == .started)
        #expect(result.device.sessionReadiness == .ready)
        #expect(result.device.bootIdentity == RebootProviderCommandExecutor.newBoot)
        let arguments = await executor.arguments()
        #expect(arguments.filter { $0 == ["-s", "emulator-5554", "reboot"] }.count == 1)
        // In place: the emulator is never killed nor relaunched, and the screen is never unlocked.
        #expect(!arguments.contains(["-s", "emulator-5554", "emu", "kill"]))
        #expect(await launcher.calls().isEmpty)
        #expect(!arguments.contains { $0.contains("input") || $0.contains("wm") })
        // The old boot, still reported once right after `reboot`, did not end the wait.
        #expect(await executor.postRebootDeviceLists() >= 4)
    }

    @Test(
        "Shutdown puts back TalkBack this process turned on when no ready Session did; another daemon's record waits",
        arguments: [true, false]
    )
    func shutdownRestoresTalkBackLeftOn(ownRecord: Bool) async throws {
        let executor = TalkBackRestoreCommandExecutor()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-android-talkback-restore-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = AndroidEmulatorAdapter(
            tools: Self.tools,
            configuration: AndroidEmulatorConfiguration(
                dataDirectory: root,
                developmentArtifactDirectory: root,
                packagedArtifactDirectory: root
            ),
            commandExecutor: executor,
            avdIsInstalled: { _, _ in true },
            clock: FixedClock(value: 99)
        )
        let deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_API_36")
        let files = AndroidTalkBackRestoreFiles(dataDirectory: root)
        let before = AndroidTalkBackSettings(
            enabledAccessibilityServices: nil,
            accessibilityEnabled: "0",
            defaultSpeechEngine: "com.google.android.tts"
        )
        try files.save(
            AndroidTalkBackRestoreRecord(
                settings: before,
                owner: ownRecord ? AndroidTalkBackRestoreFiles.processOwner : "a-dead-daemon"
            ),
            for: deviceID
        )

        #expect(await provider.shutdownAdapter().isEmpty)

        let writes = await executor.arguments().filter { $0.count == 4 && $0[2] == "shell" && $0[3].contains("settings") }
        if ownRecord {
            #expect(writes == [["-s", "emulator-5554", "shell", before.writeScript]])
            #expect(try files.load(deviceID) == nil)
        } else {
            // Not this process's change: the next acquisition puts it back.
            #expect(writes.isEmpty)
            #expect(try files.load(deviceID) != nil)
        }
    }

    @Test("Restarting a stopped AVD only starts it")
    func restartStartsStoppedAVD() async throws {
        // Restart resolves once, then start resolves again before launching.
        let executor = StartProviderCommandExecutor(initiallyStopped: true, stoppedDeviceLists: 2)
        let launcher = RecordingEmulatorLauncher()
        let root = URL(fileURLWithPath: "/tmp/trail-android-restart-stopped-test")
        let provider = AndroidEmulatorAdapter(
            tools: Self.tools,
            configuration: AndroidEmulatorConfiguration(
                dataDirectory: root,
                developmentArtifactDirectory: root,
                packagedArtifactDirectory: root,
                bootTimeoutNanoseconds: 1_000_000_000,
                bootPollIntervalNanoseconds: 1
            ),
            commandExecutor: executor,
            emulatorLauncher: launcher,
            avdIsInstalled: { _, _ in true }
        )
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: "Pixel_API_36"
        )

        let result = try await provider.restartDevice(deviceID)

        #expect(result.wasStopped)
        #expect(result.device.observedState == .started)
        #expect(await launcher.calls() == ["emulator|Pixel_API_36"])
    }

    @Test("Start waits for adb's device-list signal while the AVD is absent, not on the poll interval")
    func startFollowsDeviceListSignals() async throws {
        // Resolve plus two reads see no instance; the poll interval would take minutes.
        let executor = StartProviderCommandExecutor(initiallyStopped: true, stoppedDeviceLists: 3)
        let root = URL(fileURLWithPath: "/tmp/trail-android-start-signal-test")
        let provider = AndroidEmulatorAdapter(
            tools: Self.tools,
            configuration: AndroidEmulatorConfiguration(
                dataDirectory: root,
                developmentArtifactDirectory: root,
                packagedArtifactDirectory: root,
                bootTimeoutNanoseconds: 20_000_000_000,
                bootPollIntervalNanoseconds: 120_000_000_000,
                deviceChangeSafetyIntervalNanoseconds: 120_000_000_000
            ),
            commandExecutor: executor,
            emulatorLauncher: RecordingEmulatorLauncher(),
            deviceChanges: { Self.signals(count: 20, spacingNanoseconds: 5_000_000) },
            avdIsInstalled: { _, _ in true }
        )
        let deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_API_36")

        let result = try await provider.startDevice(deviceID)

        #expect(result.device.observedState == .started)
        #expect(result.device.sessionReadiness == .ready)
    }

    @Test("Start falls back to the safety interval when the tracker never signals")
    func startFallsBackToSafetyInterval() async throws {
        let executor = StartProviderCommandExecutor(initiallyStopped: true, stoppedDeviceLists: 3)
        let root = URL(fileURLWithPath: "/tmp/trail-android-start-safety-test")
        let provider = AndroidEmulatorAdapter(
            tools: Self.tools,
            configuration: AndroidEmulatorConfiguration(
                dataDirectory: root,
                developmentArtifactDirectory: root,
                packagedArtifactDirectory: root,
                bootTimeoutNanoseconds: 20_000_000_000,
                bootPollIntervalNanoseconds: 120_000_000_000,
                deviceChangeSafetyIntervalNanoseconds: 5_000_000
            ),
            commandExecutor: executor,
            emulatorLauncher: RecordingEmulatorLauncher(),
            deviceChanges: { AsyncStream<Void> { _ in } },
            avdIsInstalled: { _, _ in true }
        )
        let deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_API_36")

        let result = try await provider.startDevice(deviceID)

        #expect(result.device.sessionReadiness == .ready)
    }

    @Test("The change latch coalesces a signal that arrives before the wait and times out otherwise")
    func changeLatchCoalescesAndTimesOut() async {
        let latch = AndroidDeviceChangeLatch()
        await latch.signal()
        await latch.signal()
        await latch.wait(timeoutNanoseconds: 120_000_000_000) // returns at once: pending signal
        let started = ContinuousClock.now
        await latch.wait(timeoutNanoseconds: 20_000_000) // the second signal was coalesced
        #expect(ContinuousClock.now - started >= .milliseconds(15))
    }

    /// A scripted change stream: `count` signals, `spacingNanoseconds` apart, then it stays open.
    private static func signals(count: Int, spacingNanoseconds: UInt64) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let task = Task {
            for _ in 0 ..< count {
                do {
                    try await Task.sleep(nanoseconds: spacingNanoseconds)
                } catch {
                    return // The consumer dropped the stream.
                }
                continuation.yield()
            }
        }
        continuation.onTermination = { @Sendable _ in task.cancel() }
        return stream
    }

    private static let tools = AndroidHostToolResolution(
        adb: AndroidResolvedHostTool(
            tool: .adb,
            executablePath: "adb",
            source: .explicitOverride,
            searchAttempts: []
        ),
        emulator: AndroidResolvedHostTool(
            tool: .emulator,
            executablePath: "emulator",
            source: .explicitOverride,
            searchAttempts: []
        )
    )
}

extension AndroidEmulatorDeviceProviderTests {
    @Test("A Session-less fold gets its boot-posture shell only while stopped or booting, never running")
    func foldShellOnlyWhenNotRunning() async throws {
        let resolver = CountingFoldResolver()
        let provider = AndroidEmulatorAdapter(
            tools: Self.tools,
            commandExecutor: TwoFoldsCommandExecutor(),
            deviceFrameResolver: resolver,
            avdIsInstalled: { _, _ in true },
            clock: FixedClock(value: 99)
        )
        _ = try await provider.resolveShellFrame(try #require(DeviceID(rawValue: "android-emulator:Fold_Running")))
        #expect(await resolver.resolved == [])
        _ = try await provider.resolveShellFrame(try #require(DeviceID(rawValue: "android-emulator:Fold_Stopped")))
        #expect(await resolver.resolved == ["Fold_Stopped"])
    }
}

/// Two fold AVDs, one running (`emulator-5554`), one stopped.
private actor TwoFoldsCommandExecutor: AndroidCommandExecuting {
    private(set) var commands: [[String]] = []

    func run(_ command: AndroidCommand, timeoutNanoseconds: UInt64) async throws -> AndroidCommandResult {
        commands.append(command.arguments)
        let output: String
        switch command.arguments {
        case ["-list-avds"]: output = "Fold_Running\nFold_Stopped\n"
        case ["devices", "-l"]: output = "List of devices attached\nemulator-5554 device transport_id:1\n"
        case ["-s", "emulator-5554", "emu", "avd", "name"]: output = "Fold_Running\nOK\n"
        case ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"]: output = "1\n"
        case ["-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id"]:
            output = "12345678-1234-4234-8234-123456789abc\n"
        default: throw TrailError(code: .internal, message: "Unexpected provider test command.")
        }
        return AndroidCommandResult(termination: .exited(0), standardOutput: output, standardError: "")
    }
}

/// A foldable's natural geometry for every AVD; records which ones get a shell resolved.
private actor CountingFoldResolver: AndroidDeviceFrameResolving {
    private(set) var resolved: [String] = []

    func resolveDeviceFrame(forAVDName avdName: String, screenGeometry: ScreenGeometry) async -> PlatformDeviceFrame? {
        resolved.append(avdName)
        return nil
    }

    func naturalScreenGeometry(forAVDName avdName: String) async -> ScreenGeometry? {
        let pixels = try? ScreenPixelSize(width: 2_208, height: 1_840)
        guard let pixels, let viewport = try? ScreenRect(x: 0, y: 0, width: 841, height: 701) else { return nil }
        return try? ScreenGeometry(
            viewportInScreenPoints: viewport,
            pixelSize: pixels,
            scale: 2.625,
            display: ScreenDisplay(identifier: 0, panelCount: 2, posture: .unfolded, nativePixelSize: pixels, contentRotation: 0)
        )
    }

    func invalidateDeviceFrame(forAVDName avdName: String) async {}
}

private actor ProviderCommandExecutor: AndroidCommandExecuting {
    private(set) var callCount = 0

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidCommandResult {
        callCount += 1
        let output: String
        switch command.arguments {
        case ["-list-avds"]:
            output = "Pixel_API_36\n"
        case ["devices", "-l"]:
            output = "List of devices attached\nemulator-5554 device transport_id:1\n"
        case ["-s", "emulator-5554", "emu", "avd", "name"]:
            output = "Pixel_API_36\nOK\n"
        case ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"]:
            output = "1\n"
        case ["-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id"]:
            output = "12345678-1234-4234-8234-123456789abc\n"
        default:
            throw TrailError(code: .internal, message: "Unexpected provider test command.")
        }
        return AndroidCommandResult(
            termination: .exited(0),
            standardOutput: output,
            standardError: ""
        )
    }
}

private actor StartProviderCommandExecutor: AndroidCommandExecuting {
    private let initiallyStopped: Bool
    /// How many `adb devices` reads still see no running instance (one per resolve).
    private let stoppedDeviceLists: Int
    private var deviceListCount = 0
    /// Resumed-activity reads still to answer, in order; the last one repeats. Empty: the guest
    /// answers nothing the settle probe can read.
    private var resumedPackages: [String]
    private(set) var resumedReads = 0
    private(set) var snapshotSaves = 0

    init(initiallyStopped: Bool, stoppedDeviceLists: Int = 1, resumedPackages: [String] = []) {
        self.initiallyStopped = initiallyStopped
        self.stoppedDeviceLists = stoppedDeviceLists
        self.resumedPackages = resumedPackages
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds _: UInt64
    ) throws -> AndroidCommandResult {
        let output: String
        switch command.arguments {
        case ["-list-avds"]:
            output = "Pixel_API_36\n"
        case ["devices", "-l"]:
            deviceListCount += 1
            if initiallyStopped && deviceListCount <= stoppedDeviceLists {
                output = "List of devices attached\n"
            } else {
                output = "List of devices attached\nemulator-5554 device transport_id:1\n"
            }
        case ["-s", "emulator-5554", "emu", "avd", "name"]:
            output = "Pixel_API_36\nOK\n"
        case ["-s", "emulator-5554", "emu", "avd", "snapshot", "save", AndroidEmulatorQuickbootSnapshot.name]:
            snapshotSaves += 1
            output = "OK\n"
        case ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"]:
            output = "1\n"
        case ["-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id"]:
            output = "12345678-1234-4234-8234-123456789abc\n"
        case ["-s", "emulator-5554", "shell", "am", "get-current-user"]:
            output = "0\n"
        case ["-s", "emulator-5554"] + AndroidLauncherSettleProbe.homeArguments(user: .owner)
            where !resumedPackages.isEmpty:
            output = "priority=0\ncom.example.launcher/.Home\n"
        case ["-s", "emulator-5554"] + AndroidLauncherSettleProbe.resumedArguments
            where !resumedPackages.isEmpty:
            resumedReads += 1
            let package = resumedPackages.count > 1 ? resumedPackages.removeFirst() : resumedPackages[0]
            output = "  topResumedActivity=ActivityRecord{ab u0 \(package)/.Main t1}\n"
        default:
            throw TrailError(code: .internal, message: "Unexpected Android start command.")
        }
        return AndroidCommandResult(
            termination: .exited(0),
            standardOutput: output,
            standardError: ""
        )
    }
}

private actor RecordingEmulatorLauncher: AndroidEmulatorLaunching {
    private var observedCalls: [String] = []
    private let bootMode: AndroidEmulatorBootMode
    private let restored: Bool

    /// Defaults to a snapshot boot that restored, so a start issues no snapshot save.
    init(bootMode: AndroidEmulatorBootMode = .snapshot, restored: Bool = true) {
        self.bootMode = bootMode
        self.restored = restored
    }

    func launch(executablePath: String, avdName: String, coldBoot: Bool) -> AndroidEmulatorBootMode {
        observedCalls.append("\(executablePath)|\(avdName)" + (coldBoot ? "|cold" : ""))
        return coldBoot ? .cold : bootMode
    }

    func restoredSnapshot(avdName _: String) -> Bool? { restored }

    func calls() -> [String] { observedCalls }
}

private actor StopProviderCommandExecutor: AndroidCommandExecuting {
    private let bootComplete: Bool
    private var stopped = false
    private var observedArguments: [[String]] = []

    /// What `emu kill` does, per call: the first entries answer the first calls.
    enum Kill { case works, failsWhileGoingDown, failsAndStays }
    private var kills: [Kill]

    init(bootComplete: Bool, kills: [Kill] = [.works]) {
        self.bootComplete = bootComplete
        self.kills = kills
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds _: UInt64
    ) throws -> AndroidCommandResult {
        observedArguments.append(command.arguments)
        let output: String
        switch command.arguments {
        case ["-list-avds"]:
            output = "Pixel_API_36\n"
        case ["devices", "-l"]:
            output = stopped
                ? "List of devices attached\n"
                : "List of devices attached\nemulator-5554 device transport_id:1\n"
        case ["-s", "emulator-5554", "emu", "avd", "name"]:
            output = "Pixel_API_36\nOK\n"
        case ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"],
             ["-s", "emulator-5554", "shell", "getprop", "dev.bootcomplete"]:
            output = bootComplete ? "1\n" : "0\n"
        case ["-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id"]:
            output = "12345678-1234-4234-8234-123456789abc\n"
        case ["-s", "emulator-5554", "emu", "avd", "snapshot", "save", AndroidEmulatorQuickbootSnapshot.name]:
            output = "OK\n"
        case ["-s", "emulator-5554", "emu", "kill"]:
            switch kills.isEmpty ? .works : kills.removeFirst() {
            case .works:
                stopped = true
                output = "OK\n"
            case .failsWhileGoingDown:
                stopped = true
                return AndroidCommandResult(
                    termination: .exited(1), standardOutput: "", standardError: "error: closed\n"
                )
            case .failsAndStays:
                return AndroidCommandResult(
                    termination: .exited(1), standardOutput: "", standardError: "error: device offline\n"
                )
            }
        default:
            throw TrailError(code: .internal, message: "Unexpected Android stop command.")
        }
        return AndroidCommandResult(
            termination: .exited(0),
            standardOutput: output,
            standardError: ""
        )
    }

    func arguments() -> [[String]] { observedArguments }
}

/// A guest that reboots: right after `reboot` adb still reports the old boot once, then loses the
/// device, then reports it booting, and finally completed with a new `boot_id`.
private actor RebootProviderCommandExecutor: AndroidCommandExecuting {
    static let oldBoot = "12345678-1234-4234-8234-123456789abc"
    static let newBoot = "87654321-4321-4321-8321-cba987654321"

    private enum Phase { case running, oldStillUp, gone, booting, rebooted }

    private var rebooted = false
    private var postRebootLists = 0
    private var phase = Phase.running
    private var observedArguments: [[String]] = []

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds _: UInt64
    ) throws -> AndroidCommandResult {
        observedArguments.append(command.arguments)
        let output: String
        switch command.arguments {
        case ["-list-avds"]:
            output = "Pixel_API_36\n"
        case ["devices", "-l"]:
            if rebooted {
                postRebootLists += 1
                phase = switch postRebootLists {
                case 1: .oldStillUp
                case 2: .gone
                case 3: .booting
                default: .rebooted
                }
            }
            output = phase == .gone
                ? "List of devices attached\n"
                : "List of devices attached\nemulator-5554 device transport_id:1\n"
        case ["-s", "emulator-5554", "emu", "avd", "name"]:
            output = "Pixel_API_36\nOK\n"
        case ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"],
             ["-s", "emulator-5554", "shell", "getprop", "dev.bootcomplete"]:
            output = phase == .booting ? "0\n" : "1\n"
        case ["-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id"]:
            output = (phase == .rebooted ? Self.newBoot : Self.oldBoot) + "\n"
        case ["-s", "emulator-5554", "reboot"]:
            rebooted = true
            output = ""
        default:
            throw TrailError(code: .internal, message: "Unexpected Android reboot command.")
        }
        return AndroidCommandResult(
            termination: .exited(0),
            standardOutput: output,
            standardError: ""
        )
    }

    func arguments() -> [[String]] { observedArguments }
    func postRebootDeviceLists() -> Int { postRebootLists }
}

private actor TalkBackRestoreCommandExecutor: AndroidCommandExecuting {
    private var observedArguments: [[String]] = []

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds _: UInt64
    ) throws -> AndroidCommandResult {
        observedArguments.append(command.arguments)
        let output = switch command.arguments {
        case ["-list-avds"]: "Pixel_API_36\n"
        case ["devices", "-l"]: "List of devices attached\nemulator-5554 device transport_id:1\n"
        case ["-s", "emulator-5554", "emu", "avd", "name"]: "Pixel_API_36\nOK\n"
        case ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"],
             ["-s", "emulator-5554", "shell", "getprop", "dev.bootcomplete"]: "1\n"
        default: ""
        }
        return AndroidCommandResult(termination: .exited(0), standardOutput: output, standardError: "")
    }

    func arguments() -> [[String]] { observedArguments }
}

private struct FixedClock: RuntimeClock {
    let value: UInt64

    func now() -> UInt64 { value }

    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {}
}
