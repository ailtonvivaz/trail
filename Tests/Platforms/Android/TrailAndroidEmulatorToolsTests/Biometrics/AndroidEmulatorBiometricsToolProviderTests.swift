import Foundation
import Testing
import TrailAndroidEmulator
import TrailAndroidEmulatorControl
@testable import TrailAndroidEmulatorTools
@testable import TrailAndroidToolsShared
import TrailRuntime
import TrailTools

@Suite("Android Emulator Biometrics Tools")
struct AndroidEmulatorBiometricsToolProviderTests {
    private static func provider(
        executor: AndroidEnvironmentCommandExecutor,
        control: AndroidCameraFakeControl
    ) -> AndroidEmulatorToolsProvider {
        AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: executor,
            cameraLocator: AndroidCameraFakeLocator(.live(
                control: control,
                environmentFile: AndroidEmulatorEnvironmentFile(
                    avdDirectory: FileManager.default.temporaryDirectory
                        .appendingPathComponent("trail-biometrics-tests.avd")
                )
            ))
        )
    }

    @Test("Discovery offers prompt, enrollment read and responses; enrolling drives Settings")
    func discovery() throws {
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: AndroidEnvironmentCommandExecutor(),
        )
        let biometrics = try #require(
            provider.environmentCapabilities.first { $0.id == .biometrics },
        )
        #expect(biometrics.status == .degraded)
        #expect(biometrics.operations.map(\.id) == [
            "detect-prompt", "get-enrollment", "match", "non-match", "set-enrollment",
        ])
        #expect(biometrics.operations.filter { $0.status == .ready }.count == 4)
        let enroll = try #require(biometrics.operations.first { $0.id == "set-enrollment" })
        #expect(enroll.status == .degraded)
        #expect(enroll.diagnostic?.code == "android_biometric_enrollment_drives_settings")
    }

    @Test("The prompt, the sensor and the enrollment are read from the fingerprint service")
    func readsPromptAndEnrollment() async throws {
        let executor = AndroidEnvironmentCommandExecutor(
            fingerprintOutputs: [Self.dump(count: 1, authenticating: true)]
        )
        let provider = AndroidEmulatorToolsProvider(tools: androidEnvironmentHostTools(), commandExecutor: executor)
        try await withAndroidEnvironmentSessionFixture { fixture in

            let prompt = try await provider.detectBiometricPrompt(for: fixture.context)
            #expect(prompt.active)
            #expect(prompt.modality == .fingerprint)
            #expect(try await provider.biometricEnrollment(for: fixture.context))
            #expect(await provider.biometricSensor(for: fixture.context) == .fingerprint)
        }
    }

    @Test("A match touches finger 1, confirms the accepted touch and lifts the finger")
    func matchIsReadBack() async throws {
        let executor = AndroidEnvironmentCommandExecutor(fingerprintOutputs: [
            Self.dump(count: 1, authenticating: true),
            Self.dump(count: 1, accept: 1),
        ])
        let control = AndroidCameraFakeControl()
        let provider = Self.provider(executor: executor, control: control)
        try await withAndroidEnvironmentSessionFixture { fixture in

            try await provider.respondToBiometricPrompt(.match, for: fixture.context)
            let calls = await control.recordedFingerprintCalls()
            #expect(calls.map(\.fingerID) == [1, 1])
            #expect(calls.map(\.touching) == [true, false])
            #expect(!(await executor.recordedArguments()).contains { $0.contains("finger") })
        }
    }

    @Test("A match the prompt rejects reports the enrolled finger is another one, and still lifts")
    func rejectedMatchFails() async throws {
        let executor = AndroidEnvironmentCommandExecutor(fingerprintOutputs: [
            Self.dump(count: 1, authenticating: true),
            Self.dump(count: 1, reject: 1, authenticating: true),
        ])
        let control = AndroidCameraFakeControl()
        let provider = Self.provider(executor: executor, control: control)
        try await withAndroidEnvironmentSessionFixture { fixture in

            await #expect { try await provider.respondToBiometricPrompt(.match, for: fixture.context) } throws: {
                ($0 as? TrailError)?.code == .targetNotActionable
            }
            let calls = await control.recordedFingerprintCalls()
            #expect(calls.last?.fingerID == 1)
            #expect(calls.last?.touching == false)
        }
    }

    @Test("A non-match touches an unenrolled finger and confirms the rejection")
    func nonMatchIsReadBack() async throws {
        let executor = AndroidEnvironmentCommandExecutor(fingerprintOutputs: [
            Self.dump(count: 1, authenticating: true),
            Self.dump(count: 1, reject: 1, authenticating: true),
        ])
        let control = AndroidCameraFakeControl()
        let provider = Self.provider(executor: executor, control: control)
        try await withAndroidEnvironmentSessionFixture { fixture in

            try await provider.respondToBiometricPrompt(.nonMatch, for: fixture.context)
            let calls = await control.recordedFingerprintCalls()
            #expect(calls.first?.fingerID == 10)
            #expect(calls.first?.touching == true)
        }
    }

    @Test("Without a prompt or an enrollment nothing is touched")
    func refusesWithoutPromptOrEnrollment() async throws {
        for (dump, code) in [
            (Self.dump(count: 1), TrailErrorCode.targetNotFound),
            (Self.dump(count: 0, authenticating: true), TrailErrorCode.capabilityUnavailable),
        ] {
            let executor = AndroidEnvironmentCommandExecutor(fingerprintOutputs: [dump])
            let provider = AndroidEmulatorToolsProvider(tools: androidEnvironmentHostTools(), commandExecutor: executor)
            try await withAndroidEnvironmentSessionFixture { fixture in
                await #expect { try await provider.respondToBiometricPrompt(.match, for: fixture.context) } throws: {
                    ($0 as? TrailError)?.code == code
                }
                #expect(await !executor.recordedArguments().contains { $0.contains("finger") })
            }
        }
    }

    @Test("Enrolling an already enrolled emulator confirms it without opening Settings")
    func enrollWhenEnrolled() async throws {
        let executor = AndroidEnvironmentCommandExecutor(fingerprintOutputs: [Self.dump(count: 1)])
        let provider = AndroidEmulatorToolsProvider(tools: androidEnvironmentHostTools(), commandExecutor: executor)
        try await withAndroidEnvironmentSessionFixture { fixture in
            let enrolled = try await provider.setBiometricEnrollment(true, for: fixture.context)
            #expect(enrolled)
            #expect(await !executor.recordedArguments().contains { $0.joined(separator: " ").contains("am start") })
        }
    }

    @Test("Enrolling stops before Settings when the screen lock uses a credential Trail does not know")
    func enrollWithUnknownLock() async throws {
        let executor = AndroidEnvironmentCommandExecutor(
            fingerprintOutputs: [Self.dump(count: 0)],
            shellOutputs: [
                "locksettings verify 2>&1; true": "User has a lock credential, but old credential was not provided",
                "locksettings verify --old 1111 2>&1; true": "Old password provided does not match",
            ]
        )
        let provider = AndroidEmulatorToolsProvider(tools: androidEnvironmentHostTools(), commandExecutor: executor)
        try await withAndroidEnvironmentSessionFixture { fixture in
            await #expect { _ = try await provider.setBiometricEnrollment(true, for: fixture.context) } throws: {
                ($0 as? TrailError)?.details.contains { $0.key == "reason" && $0.value == "unknown_screen_lock" } == true
            }
            let commands = await executor.recordedArguments().map { $0.joined(separator: " ") }
            #expect(!commands.contains { $0.contains("am start") || $0.contains("set-pin") })
        }
    }

    @Test("Unenrolling clears the screen lock, which deletes the fingerprints, then sets the PIN back")
    func unenrollResetsThePIN() async throws {
        let executor = AndroidEnvironmentCommandExecutor(
            fingerprintOutputs: [Self.dump(count: 1), Self.dump(count: 0)],
            shellOutputs: ["locksettings verify --old 1111 2>&1; true": "Lock credential verified successfully"]
        )
        let provider = AndroidEmulatorToolsProvider(tools: androidEnvironmentHostTools(), commandExecutor: executor)
        try await withAndroidEnvironmentSessionFixture { fixture in
            #expect(try await provider.setBiometricEnrollment(false, for: fixture.context) == false)
            let commands = await executor.recordedArguments().map { $0.last ?? "" }
            let clear = try #require(commands.firstIndex(of: "locksettings clear --old 1111"))
            let setPIN = try #require(commands.firstIndex(of: "locksettings set-pin 1111"))
            #expect(clear < setPIN)
        }
    }

    @Test("Unenrolling leaves an unknown screen lock alone")
    func unenrollWithUnknownLock() async throws {
        let executor = AndroidEnvironmentCommandExecutor(fingerprintOutputs: [Self.dump(count: 1)])
        let provider = AndroidEmulatorToolsProvider(tools: androidEnvironmentHostTools(), commandExecutor: executor)
        try await withAndroidEnvironmentSessionFixture { fixture in
            await #expect { _ = try await provider.setBiometricEnrollment(false, for: fixture.context) } throws: {
                ($0 as? TrailError)?.code == .targetNotActionable
            }
            #expect(await !executor.recordedArguments().contains { $0.last?.contains("locksettings clear") == true })
        }
    }

    private static func dump(count: Int, accept: Int = 0, reject: Int = 0, authenticating: Bool = false) -> String {
        let operation = authenticating
            ? "{[12] com.android.server.biometrics.sensors.fingerprint.aidl.FingerprintAuthenticationClient, owner=com.example}"
            : "null"
        return """
        Dumping for sensorId: 0, provider: FingerprintProvider
        Fps state: 0
        {"service":"FingerprintProvider\\/default","prints":[{"id":0,"count":\(count),"accept":\(accept),"reject":\(reject),"acquire":0,"lockout":0}]}
        Current operation: \(operation)
        """
    }
}

@Suite("Android fingerprint dump")
struct AndroidFingerprintDumpTests {
    @Test("A report without counters is a protocol mismatch")
    func malformed() {
        #expect(throws: TrailError.self) { try AndroidFingerprintDump("Fps state: 0\n") }
    }

    @Test("The lock screen's own fingerprint wait is told apart from an app's prompt")
    func lockScreenAuthentication() throws {
        let counters = #"{"service":"FingerprintProvider\/default","prints":[{"id":0,"count":1,"accept":0,"reject":0}]}"#
        func dump(owner: String) -> String {
            """
            \(counters)
            Current operation: {[48] com.android.server.biometrics.sensors.fingerprint.aidl.FingerprintAuthenticationClient, proto=3, owner=\(owner), cookie=0, requestId=9, userId=0}, State: 2
            """
        }
        let lockScreen = try AndroidFingerprintDump(dump(owner: "com.android.systemui"))
        #expect(lockScreen.authenticating && lockScreen.authenticatingForLockScreen)
        let app = try AndroidFingerprintDump(dump(owner: "com.trail.sample"))
        #expect(app.authenticating && !app.authenticatingForLockScreen)
    }

    @Test("A new enrollment touches the next finger, never the matching or the non-matching one")
    func enrollmentFinger() {
        #expect(AndroidEmulatorToolsProvider.enrollmentFingerID(enrolledCount: 0) == 1)
        #expect(AndroidEmulatorToolsProvider.enrollmentFingerID(enrolledCount: 1) == 2)
        #expect(AndroidEmulatorToolsProvider.enrollmentFingerID(enrolledCount: 8) == 9)
        #expect(AndroidEmulatorToolsProvider.enrollmentFingerID(enrolledCount: 9) == nil)
    }

    @Test("Settings enrolling is read from the service's operation, not from the screen")
    func enrolling() throws {
        // API 36, "Touch the sensor" in Settings.
        let enrolling = try AndroidFingerprintDump("""
        {"service":"FingerprintProvider\\/default","prints":[{"id":0,"count":0,"accept":0,"reject":0}]}
        Current operation: {[35] com.android.server.biometrics.sensors.fingerprint.aidl.FingerprintEnrollClient, proto=2, owner=com.android.settings, cookie=0, requestId=7, userId=0}, State: 2
        """)
        #expect(enrolling.enrolling && !enrolling.authenticating)
        let idle = try AndroidFingerprintDump("""
        {"service":"FingerprintProvider\\/default","prints":[{"id":0,"count":1,"accept":0,"reject":0}]}
        Current operation: null
        """)
        #expect(!idle.enrolling)
    }
}

@Suite("Android fingerprint pacing")
struct AndroidFingerprintPacerTests {
    private let device = try! DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_9_API_36")

    @Test("No failure, no wait")
    func noFailure() async {
        #expect(await AndroidFingerprintPacer().delayBeforeTouch(on: device) == .zero)
    }

    @Test("A failure holds the next touch past the HAL's 500 ms back-off")
    func waitsAfterFailure() async {
        let pacer = AndroidFingerprintPacer()
        await pacer.recordFailure(on: device)
        let wait = await pacer.delayBeforeTouch(on: device)
        #expect(wait > .milliseconds(400))
        #expect(wait <= .milliseconds(600))
    }

    @Test("A match ends the failure streak")
    func matchResets() async {
        let pacer = AndroidFingerprintPacer()
        await pacer.recordFailure(on: device)
        await pacer.recordSuccess(on: device)
        #expect(await pacer.delayBeforeTouch(on: device) == .zero)
    }

    @Test("Back-off and expiry follow the ranchu HAL's table")
    func table() {
        #expect(AndroidFingerprintPacer.backoff(after: 1) == .milliseconds(500))
        #expect(AndroidFingerprintPacer.backoff(after: 3) == .seconds(3))
        #expect(AndroidFingerprintPacer.backoff(after: 5) == .seconds(10))
        #expect(AndroidFingerprintPacer.expiration(after: 2) == .seconds(10))
        #expect(AndroidFingerprintPacer.expiration(after: 4) == .seconds(60))
        #expect(AndroidFingerprintPacer.expiration(after: 9) == .seconds(600))
    }
}
