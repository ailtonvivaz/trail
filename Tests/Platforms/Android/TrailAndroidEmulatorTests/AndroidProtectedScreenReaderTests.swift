import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite("Android protected screen (FLAG_SECURE) read")
struct AndroidProtectedScreenReaderTests {
    typealias Fixtures = AndroidProtectedScreenFixtures

    @Test("An unlocked app without secure windows is not protected")
    func unlockedIsNotProtected() {
        #expect(AndroidProtectedScreenReader.protectedScreen(from: Fixtures.unlocked) == nil)
    }

    @Test("The clock lock screen shows in the mirror: not protected")
    func clockLockScreenIsNotProtected() {
        #expect(AndroidProtectedScreenReader.protectedScreen(from: Fixtures.clockLockScreen) == nil)
    }

    /// The clock lock screen (visible, not secure shade) plus what the guest script prints when the
    /// keyguard shows: the lock section with the keyguard token and the credential line.
    private static func keyguard(
        credential: String,
        deviceLocked: String? = "0",
        showing: Bool = true
    ) -> String {
        Fixtures.clockLockScreen + "\n\(AndroidProtectedScreenReader.lockMarker)\n"
            + (showing ? "\(AndroidProtectedScreenReader.keyguardToken)\n" : "")
            + "    CredentialType: \(credential)\n"
            + (deviceLocked.map {
                "    User \"Owner\" (id=0, flags=0x13) (current) (visible): trusted=0, trustManaged=0, "
                    + "deviceLocked=\($0), isActiveUnlockRunning=0\n"
            } ?? "")
    }

    @Test("Keyguard up with the device not locked (no credential) is the swipe lock screen")
    func swipeKeyguardIsLockScreen() {
        let screen = AndroidProtectedScreenReader.protectedScreen(from: Self.keyguard(credential: "NONE"))
        #expect(screen == ProtectedScreen(kind: .lockScreen, credential: .swipe))
        #expect(screen?.isSwipeLock == true)
    }

    @Test("A PIN device in the fold grace period (not locked) is the same swipe state")
    func foldGraceIsSwipe() {
        #expect(AndroidProtectedScreenReader.protectedScreen(from: Self.keyguard(credential: "PIN"))
            == ProtectedScreen(kind: .lockScreen, credential: .swipe))
    }

    @Test("A locked secured device on the clock lock screen stays unreported, as before")
    func lockedClockLockScreenUnchanged() {
        #expect(AndroidProtectedScreenReader.protectedScreen(
            from: Self.keyguard(credential: "PIN", deviceLocked: "1")
        ) == nil)
    }

    @Test("Where the capture is the device's own, a locked keyguard is the credential's lock screen")
    func lockedKeyguardOnDeviceCapture() {
        // moto g54 (Android 15): clock and pattern bouncer black in screencap, no window SECURE.
        #expect(AndroidProtectedScreenReader.protectedScreen(
            from: Self.keyguard(credential: "PATTERN", deviceLocked: "1"),
            lockedKeyguardOutOfCapture: true
        ) == ProtectedScreen(kind: .lockScreen, credential: .pattern))
        #expect(AndroidProtectedScreenReader.protectedScreen(
            from: Self.keyguard(credential: "PIN", deviceLocked: "0"),
            lockedKeyguardOutOfCapture: true
        ) == ProtectedScreen(kind: .lockScreen, credential: .swipe))
        #expect(AndroidProtectedScreenReader.protectedScreen(
            from: Self.keyguard(credential: "PIN", deviceLocked: nil),
            lockedKeyguardOutOfCapture: true
        ) == nil)
    }

    @Test("A PIN or password device shows its clock lock screen in every capture: unreported until the entry is up")
    func lockedClockWithTypedCredentialIsUnreported() {
        // moto g54 (Android 15, PIN): the clock shows in screencap and the stream; the entry flags the shade SECURE.
        for credential in ["PIN", "PASSWORD"] {
            #expect(AndroidProtectedScreenReader.protectedScreen(
                from: Self.keyguard(credential: credential, deviceLocked: "1"),
                lockedKeyguardOutOfCapture: true
            ) == nil)
        }
    }

    @Test("Without the trust line the lock state is unknown: unreported")
    func unknownLockStateUnreported() {
        #expect(AndroidProtectedScreenReader.protectedScreen(
            from: Self.keyguard(credential: "NONE", deviceLocked: nil)
        ) == nil)
    }

    @Test("deviceLocked reads 0/1/true/false from the trust line", arguments: [
        ("a deviceLocked=1, b", true),
        ("deviceLocked=true", true),
        ("deviceLocked=0,", false),
        ("deviceLocked=false", false),
        ("nothing", nil),
    ] as [(String, Bool?)])
    func deviceLockedParsing(line: String, locked: Bool?) {
        #expect(AndroidProtectedScreenReader.deviceLocked(line[...]) == locked)
    }

    @Test("Without the keyguard token the shade alone says nothing")
    func shadeWithoutKeyguardIsNotALock() {
        #expect(AndroidProtectedScreenReader.protectedScreen(
            from: Self.keyguard(credential: "NONE", showing: false)
        ) == nil)
    }

    @Test("A hidden shade with a stale keyguard line is not a lock screen")
    func hiddenShadeIsNotALock() {
        let output = Fixtures.unlocked + "\n\(AndroidProtectedScreenReader.lockMarker)\n"
            + "\(AndroidProtectedScreenReader.keyguardToken)\n    CredentialType: NONE\n"
        #expect(AndroidProtectedScreenReader.protectedScreen(from: output) == nil)
    }

    @Test("The bouncer is the secure NotificationShade, with the credential type")
    func bouncerIsLockScreen() {
        #expect(AndroidProtectedScreenReader.protectedScreen(from: Fixtures.bouncer)
            == ProtectedScreen(kind: .lockScreen, credential: .pin))
    }

    @Test("A bouncer without the credential section still reads as the lock screen")
    func bouncerWithoutCredential() {
        let output = Fixtures.bouncer.components(separatedBy: AndroidProtectedScreenReader.lockMarker)[0]
        #expect(AndroidProtectedScreenReader.protectedScreen(from: output)
            == ProtectedScreen(kind: .lockScreen, credential: nil))
    }

    @Test("The fingerprint sheet is the BiometricPrompt window, owned by the asking app")
    func biometricPrompt() {
        #expect(AndroidProtectedScreenReader.protectedScreen(from: Fixtures.biometricPrompt)
            == ProtectedScreen(kind: .biometricPrompt, packageName: "com.trail.sample"))
    }

    @Test("Settings asking for the PIN is a credential confirmation, with the credential type")
    func credentialConfirmation() {
        #expect(AndroidProtectedScreenReader.protectedScreen(from: Fixtures.settingsConfirmCredential)
            == ProtectedScreen(kind: .credentialConfirmation))
        let lock = "\n\(AndroidProtectedScreenReader.lockMarker)\nCredentialType: PIN\n"
        #expect(AndroidProtectedScreenReader.protectedScreen(from: Fixtures.settingsConfirmCredential + lock)
            == ProtectedScreen(kind: .credentialConfirmation, credential: .pin))
    }

    @Test("Settings' credential confirmation activities are told from an app's own screens", arguments: [
        ("com.android.settings/com.android.settings.password.ConfirmLockPassword$InternalActivity", true),
        ("com.android.settings/.password.ConfirmLockPattern", true),
        ("com.android.settings/com.android.settings.password.ConfirmDeviceCredentialActivity", true),
        ("com.bank/com.bank.ConfirmTransfer", false),
        ("NotificationShade", false),
    ])
    func credentialConfirmationWindowNames(name: String, isConfirmation: Bool) {
        #expect(AndroidProtectedScreenReader.isCredentialConfirmation(windowName: name) == isConfirmation)
    }

    @Test("Another visible secure window is the app's, by package; repeated sections never count")
    func applicationWindow() {
        let bank = Fixtures.settingsConfirmCredential.replacingOccurrences(
            of: "com.android.settings/com.android.settings.password.ConfirmLockPassword$InternalActivity",
            with: "com.android.settings/com.android.settings.SecureScreen"
        )
        #expect(AndroidProtectedScreenReader.protectedScreen(from: bank)
            == ProtectedScreen(kind: .application, packageName: "com.android.settings"))
        // The Settings window appears again under `Hiding System Alert Windows:`; only the
        // `Window #N` block is a window.
        let windows = AndroidProtectedScreenReader.windows(in: Fixtures.settingsConfirmCredential[...])
        #expect(windows.filter { $0.name.hasPrefix("com.android.settings/") && $0.isSecure }.count == 1)
        #expect(windows.map(\.index) == Array(0..<windows.count))
    }

    @Test("The keyboard over a secure window is read after every other section")
    func keyboardShown() {
        let keyboard = "\n\(AndroidProtectedScreenReader.keyboardMarker)\n    mInputShown=true\n"
        #expect(AndroidProtectedScreenReader.protectedScreen(from: Fixtures.settingsConfirmCredential + keyboard)
            == ProtectedScreen(kind: .credentialConfirmation, keyboardShown: true))
        // After the lock section the credential still reads.
        #expect(AndroidProtectedScreenReader.protectedScreen(from: Fixtures.bouncer + keyboard)
            == ProtectedScreen(kind: .lockScreen, credential: .pin, keyboardShown: true))
        let hidden = "\n\(AndroidProtectedScreenReader.keyboardMarker)\n    mInputShown=false\n"
        #expect(AndroidProtectedScreenReader.protectedScreen(from: Fixtures.biometricPrompt + hidden)
            == ProtectedScreen(kind: .biometricPrompt, packageName: "com.trail.sample"))
    }

    @Test("Window blocks parse name, package, flags and visibility")
    func windowBlocks() throws {
        let windows = AndroidProtectedScreenReader.windows(in: Fixtures.bouncer[...])
        let shade = try #require(windows.first { $0.name == "NotificationShade" })
        #expect(shade.index == 3)
        #expect(shade.packageName == "com.android.systemui")
        #expect(shade.isSecure)
        #expect(shade.isVisible)
        let app = try #require(windows.first { $0.name == "com.trail.sample/com.trail.sample.MainActivity" })
        #expect(app.packageName == "com.trail.sample")
        #expect(!app.isVisible)
    }

    @Test("The top-most (lowest index) visible secure window wins; hidden ones never count")
    func topMostWins() {
        let output = """
          Window #0 Window{1 u0 StatusBar}:
            mOwnerUid=1 showForAllUsers=true package=com.android.systemui appop=NONE
              fl=NOT_FOCUSABLE
            isVisible=true
          Window #1 Window{2 u0 com.bank/com.bank.Pin}:
            mOwnerUid=2 showForAllUsers=false package=com.bank appop=NONE
              fl=LAYOUT_IN_SCREEN SECURE
            isVisible=true
          Window #2 Window{3 u0 com.other/com.other.Main}:
            mOwnerUid=3 showForAllUsers=false package=com.other appop=NONE
              fl=SECURE
            isVisible=true
          Window #3 Window{4 u0 com.hidden/com.hidden.Main}:
            mOwnerUid=4 showForAllUsers=false package=com.hidden appop=NONE
              fl=SECURE
            isVisible=false
        """
        #expect(AndroidProtectedScreenReader.protectedScreen(from: output)
            == ProtectedScreen(kind: .application, packageName: "com.bank"))
    }

    @Test("Credential types map from lock_settings; None and unknown values give no credential")
    func credentials() {
        #expect(AndroidProtectedScreenReader.credential("    CredentialType: PIN") == .pin)
        #expect(AndroidProtectedScreenReader.credential("    CredentialType: Password") == .password)
        #expect(AndroidProtectedScreenReader.credential("    CredentialType: Pattern") == .pattern)
        #expect(AndroidProtectedScreenReader.credential("    CredentialType: None") == nil)
        #expect(AndroidProtectedScreenReader.credential("    CredentialType: Mystery") == nil)
        #expect(AndroidProtectedScreenReader.credential("") == nil)
    }

    @Test("No fingerprint client leaves the prompt's app unknown")
    func biometricWithoutClient() {
        #expect(AndroidProtectedScreenReader.biometricOwner("Current operation: null") == nil)
    }

    @Test("The guest script reads the credential only behind a secure shade and stays one shell")
    func scriptShape() {
        let script = AndroidProtectedScreenReader.shellScript
        #expect(script.contains("dumpsys window windows"))
        #expect(script.contains("grep -m 1 'CredentialType:'"))
        #expect(script.contains("NotificationShade}:"))
        #expect(script.contains("BiometricPrompt}:"))
        #expect(script.contains("isKeyguardShowing=true"))
        #expect(script.contains(AndroidProtectedScreenReader.keyguardToken))
        #expect(script.contains("dumpsys trust"))
        #expect(!script.contains("\n"))
    }

    @Test("The Session reads it in one adb shell round trip, locked or not")
    func connectionReadsOverADB() async throws {
        let executor = ProtectedScreenADBExecutor(output: Fixtures.bouncer)
        let connection = try Self.lockedConnection(executor: executor)
        #expect(try await connection.protectedScreen() == ProtectedScreen(kind: .lockScreen, credential: .pin))
        let commands = await executor.commands
        #expect(commands.count == 1)
        #expect(commands.first?.arguments == [
            "-s", "emulator-5554", "shell", AndroidProtectedScreenReader.shellScript,
        ])
        _ = await connection.shutdown()
    }

    @Test("A failed ADB read is a retryable host transport error")
    func failedReadThrows() async throws {
        let executor = ProtectedScreenADBExecutor(output: "", termination: .exited(1))
        let connection = try Self.lockedConnection(executor: executor)
        await #expect {
            _ = try await connection.protectedScreen()
        } throws: { error in
            (error as? TrailError)?.code == .hostTransportUnavailable
        }
        _ = await connection.shutdown()
    }

    private static func lockedConnection(
        executor: ProtectedScreenADBExecutor
    ) throws -> AndroidEmulatorSessionConnection {
        let deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_API_36")
        let token = GenerationToken(
            daemonBootID: "daemon-protected",
            deviceID: deviceID,
            bootIdentity: "12345678-1234-4234-8234-123456789abc",
            ordinal: 1,
            sessionID: "session-protected"
        )
        let cleanup = AndroidRunnerSessionCleanup(
            adbPath: "adb",
            serial: "emulator-5554",
            token: token,
            processSupervisor: AndroidRunnerProcessSupervisor(commandExecutor: executor),
            state: AndroidRunnerGenerationState(deviceKind: "Android Emulator"),
            timeoutNanoseconds: 1_000_000_000
        )
        return AndroidEmulatorSessionConnection(
            connection: nil,
            cleanup: cleanup,
            screenshotCapturer: AndroidScreenshotCapturer(),
            adbPath: "adb",
            serial: "emulator-5554",
            screenshotDeadlineNanoseconds: 1_000_000_000,
            commandExecutor: executor
        )
    }
}

actor ProtectedScreenADBExecutor: AndroidCommandExecuting {
    private(set) var commands: [AndroidCommand] = []
    private let output: String
    private let termination: AndroidCommandTermination

    init(output: String, termination: AndroidCommandTermination = .exited(0)) {
        self.output = output
        self.termination = termination
    }

    func run(_ command: AndroidCommand, timeoutNanoseconds _: UInt64) async throws -> AndroidCommandResult {
        if command.arguments.contains(AndroidProtectedScreenReader.shellScript) {
            commands.append(command)
            return AndroidCommandResult(termination: termination, standardOutput: output, standardError: "")
        }
        // Teardown's own ADB calls (process cleanup) find nothing to stop.
        return AndroidCommandResult(termination: .exited(1), standardOutput: "", standardError: "")
    }
}
