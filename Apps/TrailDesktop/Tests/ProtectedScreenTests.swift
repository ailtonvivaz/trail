import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Protected screen presentation")
struct ProtectedScreenPresentationTests {
    private func resolve(
        _ screen: DesktopProtectedScreen?,
        enrolling: Bool = false,
        overlay: Bool = false,
        selected: Bool = true,
        names: [String: String] = [:]
    ) -> ProtectedScreenPresentation? {
        ProtectedScreenPresentation.resolve(
            screen: screen,
            isEnrollingOnDevice: enrolling,
            biometricOverlayShowing: overlay,
            hasSelectedApplication: selected,
            applicationName: { names[$0] }
        )
    }

    @Test("Nothing protected draws nothing")
    func nothingProtected() {
        #expect(resolve(nil) == nil)
    }

    @Test("Enrolling covers the screen even before the daemon reads it")
    func enrollingWins() {
        #expect(resolve(nil, enrolling: true) == .enrolling)
        #expect(resolve(
            DesktopProtectedScreen(kind: .application, packageName: "com.android.settings"),
            enrolling: true
        ) == .enrolling)
    }

    @Test("The lock screen carries its credential")
    func lockScreen() {
        for credential in [DesktopLockCredential.pin, .password, .pattern, nil] {
            #expect(resolve(DesktopProtectedScreen(kind: .lockScreen(credential), packageName: nil)) == .locked(credential))
        }
    }

    @Test("Android asking for the credential outside the lock screen carries it too")
    func credentialConfirmation() {
        for credential in [DesktopLockCredential.pin, .password, .pattern, nil] {
            #expect(resolve(DesktopProtectedScreen(kind: .credentialConfirmation(credential), packageName: nil))
                == .confirmingCredential(credential))
        }
    }

    @Test("A biometric prompt stays on glass while the overlay shows it")
    func biometricPrompt() {
        let prompt = DesktopProtectedScreen(kind: .biometricPrompt, packageName: "com.bank")
        #expect(resolve(prompt, overlay: true) == nil)
        #expect(resolve(prompt, overlay: false, selected: false) == .biometricPrompt(needsApplication: true))
        #expect(resolve(prompt, overlay: false, selected: true) == .biometricPrompt(needsApplication: false))
    }

    @Test("A protected app screen names the app, its package, or nobody")
    func applicationName() {
        #expect(resolve(
            DesktopProtectedScreen(kind: .application, packageName: "com.bank"),
            names: ["com.bank": "Bank"]
        ) == .application(appName: "Bank"))
        #expect(resolve(
            DesktopProtectedScreen(kind: .application, packageName: "com.unknown")
        ) == .application(appName: "com.unknown"))
        #expect(resolve(
            DesktopProtectedScreen(kind: .application, packageName: nil)
        ) == .application(appName: nil))
    }
}

@Suite("Protected screen controller")
struct ProtectedScreenControllerTests {
    @MainActor
    @Test("Publishes each change and clears when the watch ends")
    func publishesChanges() async {
        let locked = DesktopProtectedScreen(kind: .lockScreen(.pin), packageName: nil)
        let service = ProtectedScreenObservationSpy()
        let controller = ProtectedScreenController(deviceID: "android:one", service: service, cadence: .milliseconds(1))

        let watch = Task { await controller.watch() }
        #expect(await eventuallyProtected { await service.isObserved })
        await service.push(.success(nil))
        await service.push(.success(locked))
        #expect(await eventuallyProtected { controller.screen == locked })
        watch.cancel()
        await watch.value
        #expect(controller.screen == nil)
        #expect(await service.observeCount == 1)
    }

    @MainActor
    @Test("Leaving a protected screen asks once for the picture back; ending the watch does not")
    func leavingProtectedScreenResynchronizes() async {
        let app = DesktopProtectedScreen(kind: .application, packageName: "com.bank")
        let service = ProtectedScreenObservationSpy()
        let controller = ProtectedScreenController(deviceID: "android:one", service: service, cadence: .milliseconds(1))
        var left = 0
        controller.onProtectedScreenLeft = { left += 1 }

        let watch = Task { await controller.watch() }
        #expect(await eventuallyProtected { await service.isObserved })
        for reading in [nil, app, nil, app] as [DesktopProtectedScreen?] {
            await service.push(.success(reading))
        }
        #expect(await eventuallyProtected { left == 1 && controller.screen == app })
        watch.cancel()
        await watch.value
        #expect(left == 1)
        #expect(controller.screen == nil)
    }

    @MainActor
    @Test("nextRead answers with the next pushed reading, the standing screen when none comes, and at once without a watch")
    func nextReadWaitsForTheNextReading() async {
        let app = DesktopProtectedScreen(kind: .application, packageName: "com.bank")
        let service = ProtectedScreenObservationSpy()
        let controller = ProtectedScreenController(deviceID: "android:one", service: service, cadence: .milliseconds(50))
        #expect(await controller.nextRead() == nil)

        let watch = Task { await controller.watch() }
        #expect(await eventuallyProtected { await service.isObserved })
        await service.push(.success(app))
        #expect(await eventuallyProtected { controller.screen == app })
        // Nothing pushed within the wait: the screen stayed. The Desktop never reads the device.
        #expect(await controller.nextRead() == app)
        #expect(await service.finiteReadCount == 0)
        // A pushed reading after the request answers it.
        let next = Task { await controller.nextRead() }
        await service.push(.success(nil))
        #expect(await next.value == nil)
        watch.cancel()
        await watch.value
    }

    @MainActor
    @Test("After an unlock, the daemon's push answers nextRead and the notice leaves")
    func nextReadFollowsThePushedUnlock() async {
        let locked = DesktopProtectedScreen(kind: .lockScreen(.pin), packageName: nil)
        let service = ProtectedScreenObservationSpy()
        let controller = ProtectedScreenController(deviceID: "android:one", service: service, cadence: .seconds(5))
        var left = 0
        controller.onProtectedScreenLeft = { left += 1 }

        let watch = Task { await controller.watch() }
        #expect(await eventuallyProtected { await service.isObserved })
        await service.push(.success(locked))
        #expect(await eventuallyProtected { controller.screen == locked })
        // The PIN went in; the daemon (reading every second while the Runner is down) pushes it.
        let next = Task { await controller.nextRead() }
        await service.push(.success(nil))
        #expect(await next.value == nil)
        #expect(await service.finiteReadCount == 0)
        #expect(controller.screen == nil)
        #expect(left == 1)
        watch.cancel()
        await watch.value
    }

    @MainActor
    @Test("A mirror that shows protected screens stops the watch with no notice")
    func shownByMirrorStops() async {
        let service = ShownByMirrorService()
        let controller = ProtectedScreenController(
            deviceID: "android-emulator:one",
            service: service,
            cadence: .milliseconds(1)
        )

        await controller.watch()
        #expect(controller.isShownByMirror)
        #expect(controller.screen == nil)
        await controller.watch()
        #expect(await service.readCount == 1)
    }

    @MainActor
    @Test("A failed reading keeps the screen for a while; an unreadable device drops it")
    func failuresClearAfterGrace() async {
        let app = DesktopProtectedScreen(kind: .application, packageName: "com.bank")
        let service = ProtectedScreenObservationSpy()
        let controller = ProtectedScreenController(
            deviceID: "android:one",
            service: service,
            cadence: .milliseconds(20),
            failuresBeforeClearing: 2
        )

        let watch = Task { await controller.watch() }
        #expect(await eventuallyProtected { await service.isObserved })
        await service.push(.success(app))
        #expect(await eventuallyProtected { controller.screen == app })
        await service.push(.failure(ProtectedScreenTestError.transient))
        // A good reading inside the grace ends it: the screen never went.
        await service.push(.success(app))
        do {
            try await Task.sleep(for: .milliseconds(80))
        } catch {
            Issue.record("The test was cancelled while waiting past the grace")
        }
        #expect(controller.screen == app)
        await service.push(.failure(ProtectedScreenTestError.transient))
        #expect(await eventuallyProtected { controller.screen == nil })
        watch.cancel()
        await watch.value
    }
}

private enum ProtectedScreenTestError: Error {
    case transient
}

/// The daemon's `protectedScreen` topic, fed reading by reading by the test.
private actor ProtectedScreenObservationSpy: DesktopProtectedScreenServicing {
    private var continuation: AsyncThrowingStream<DesktopObserved<DesktopProtectedScreenReading>, any Error>.Continuation?
    private(set) var observeCount = 0
    /// Finite reads (`nextRead()` when no push came in time); the watch itself never reads.
    private(set) var finiteReadCount = 0
    /// What a finite read of the device finds.
    private var deviceScreen: DesktopProtectedScreen?
    var isObserved: Bool { continuation != nil }

    func protectedScreen(deviceID: String) async throws -> DesktopProtectedScreen? {
        finiteReadCount += 1
        return deviceScreen
    }

    func setDeviceScreen(_ screen: DesktopProtectedScreen?) {
        deviceScreen = screen
    }

    func observeProtectedScreen(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopProtectedScreenReading>, any Error> {
        observeCount += 1
        let (stream, continuation) = AsyncThrowingStream.makeStream(
            of: DesktopObserved<DesktopProtectedScreenReading>.self,
            throwing: (any Error).self
        )
        self.continuation = continuation
        return stream
    }

    func push(_ reading: Result<DesktopProtectedScreen?, any Error>) {
        continuation?.yield(.value(reading.map { .hidden($0) }))
    }
}

/// The Android Emulator over gRPC: its mirror shows the lock screen itself.
private actor ShownByMirrorService: DesktopProtectedScreenServicing {
    private(set) var readCount = 0

    func protectedScreen(deviceID: String) async throws -> DesktopProtectedScreen? {
        Issue.record("The watch reads protectedScreenRead")
        return nil
    }

    func protectedScreenRead(deviceID: String) async throws -> DesktopProtectedScreenRead {
        readCount += 1
        return .shownByMirror
    }
}

@MainActor
private func eventuallyProtected(
    timeout: Duration = .seconds(2),
    _ condition: @MainActor () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        do {
            try await Task.sleep(for: .milliseconds(2))
        } catch {
            return await condition()
        }
    }
    return await condition()
}

@Suite("Protected screen service mapping")
struct DesktopProtectedScreenServiceTests {
    @Test("Client reads map onto the Desktop model")
    func mapping() {
        #expect(TrailDesktopService.protectedScreen(ProtectedScreen(kind: .lockScreen, credential: .password))
            == DesktopProtectedScreen(kind: .lockScreen(.password), packageName: nil))
        #expect(TrailDesktopService.protectedScreen(ProtectedScreen(kind: .lockScreen))
            == DesktopProtectedScreen(kind: .lockScreen(nil), packageName: nil))
        #expect(TrailDesktopService.protectedScreen(ProtectedScreen(kind: .biometricPrompt, packageName: "com.bank"))
            == DesktopProtectedScreen(kind: .biometricPrompt, packageName: "com.bank"))
        #expect(TrailDesktopService.protectedScreen(ProtectedScreen(kind: .application, packageName: "com.bank"))
            == DesktopProtectedScreen(kind: .application, packageName: "com.bank"))
    }
}
