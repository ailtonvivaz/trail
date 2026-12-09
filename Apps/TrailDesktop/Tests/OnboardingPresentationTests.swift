import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@MainActor
@Suite("Onboarding presentation")
struct OnboardingPresentationTests {
    @Test("The pages are the intro, This Mac and the last page; the last one is last")
    func steps() {
        let presentation = OnboardingPresentation()
        #expect(presentation.steps == [.intro, .mac, .done])
        #expect(!presentation.isLast(0) && !presentation.isLast(1) && presentation.isLast(2))
        #expect(OnboardingPresentation(steps: [.intro]).isLast(0))
    }

    @Test("Agents joins the pages only when a coding agent was found on this Mac")
    func stepsFollowAgentDetection() {
        #expect(OnboardingPresentation(agentsDetected: false).steps == [.intro, .mac, .done])
        let with = OnboardingPresentation(agentsDetected: true)
        #expect(with.steps == [.intro, .mac, .agents, .done])
        #expect(!with.isLast(2) && with.isLast(3))

        let found = DesktopAgentIntegrationSnapshot(
            agent: .codex, mcpState: .notRegistered, skillState: .notInstalled, isDetected: true
        )
        let absent = DesktopAgentIntegrationSnapshot(
            agent: .claudeCode, mcpState: .registered, skillState: .installed, isDetected: false
        )
        #expect(OnboardingPresentation.agentsDetected(in: [absent, found]))
        #expect(!OnboardingPresentation.agentsDetected(in: [absent]))
        #expect(!OnboardingPresentation.agentsDetected(in: []))
    }

    @Test("A page that leaves the flow does not leave the index past the end")
    func updatingPresentationClampsIndex() throws {
        let suite = "onboarding-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = OnboardingController(defaults: defaults, presentation: OnboardingPresentation(agentsDetected: true))
        controller.next()
        controller.next()
        controller.next()
        #expect(controller.current == .done)
        controller.update(presentation: OnboardingPresentation(agentsDetected: false))
        #expect(controller.steps == [.intro, .mac, .done] && controller.current == .done)
    }

    @Test("The target is the first available device of a ready platform, preferring the one setup made")
    func readyTargetPrefersMadeDevice() {
        let snapshot = Self.snapshot(ios: .ready, iosDevice: "iPhone Made", android: .needsAction)
        let devices = [
            Self.device("ios:other", "iPhone Other", .iOS),
            Self.device("ios:made", "iPhone Made", .iOS),
            Self.device("android:a", "Pixel", .android),
        ]
        #expect(OnboardingPresentation.readyTarget(snapshot: snapshot, devices: devices) == "ios:made")
    }

    @Test("A platform that is not ready, skipped or without an available device is passed over")
    func readyTargetSkipsUnusable() {
        let snapshot = Self.snapshot(ios: .ready, iosDevice: nil, android: .ready)
        let devices = [
            Self.device("ios:gone", "iPhone", .iOS, state: .unavailable),
            Self.device("android:a", "Pixel", .android),
        ]
        #expect(OnboardingPresentation.readyTarget(snapshot: snapshot, devices: devices) == "android:a")
        #expect(OnboardingPresentation.readyTarget(snapshot: snapshot, devices: devices, skipped: [.android]) == nil)
        #expect(OnboardingPresentation.readyTarget(snapshot: Self.snapshot(ios: .needsAction, iosDevice: nil, android: .checking), devices: devices) == nil)
        #expect(OnboardingPresentation.readyTarget(snapshot: nil, devices: devices) == nil)
    }

    @Test("Without a ready platform the target is the physical device the card calls ready, probed or not")
    func readyTargetFallsBackToPhysical() {
        let snapshot = Self.snapshot(ios: .needsAction, iosDevice: nil, android: .needsAction)
        func phone(readiness: DesktopSessionReadiness, state: DesktopDeviceState = .started) -> DesktopDevice {
            DesktopDevice(
                id: "android:usb", reference: "android:usb", platform: .android, name: "Moto", runtime: nil,
                state: state, readiness: readiness, diagnosticCode: nil, isPhysical: true, presence: .connected
            )
        }
        // The card has not said ready: nothing to open, whatever the session says.
        #expect(OnboardingPresentation.readyTarget(snapshot: snapshot, devices: [phone(readiness: .ready)]) == nil)
        // The card says ready while the session was never probed (`notProbed`): it is the target.
        for readiness in [DesktopSessionReadiness.notProbed, .probing, .ready] {
            #expect(OnboardingPresentation.readyTarget(
                snapshot: snapshot, devices: [phone(readiness: readiness)], physicalReadyID: "android:usb"
            ) == "android:usb")
        }
        // Another device, a device that left the cable or an unavailable one is not.
        #expect(OnboardingPresentation.readyTarget(
            snapshot: snapshot, devices: [phone(readiness: .notProbed)], physicalReadyID: "android:other"
        ) == nil)
        #expect(OnboardingPresentation.readyTarget(
            snapshot: snapshot, devices: [phone(readiness: .notProbed, state: .unavailable)], physicalReadyID: "android:usb"
        ) == nil)
        // A ready platform still comes first.
        let ready = Self.snapshot(ios: .ready, iosDevice: nil, android: .needsAction)
        let sim = Self.device("ios:sim", "iPhone Sim", .iOS)
        #expect(OnboardingPresentation.readyTarget(
            snapshot: ready, devices: [phone(readiness: .notProbed), sim], physicalReadyID: "android:usb"
        ) == "ios:sim")
    }

    @Test("Completion is read and written in the defaults, and a launch argument wins without writing")
    func completion() throws {
        let suite = "onboarding-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = OnboardingController(defaults: defaults)
        #expect(!controller.isCompleted)
        var closed = 0
        var handedOff = 0
        controller.close = { closed += 1 }
        var quit = 0
        controller.onFinish = { handedOff += 1 }
        controller.onQuit = { quit += 1 }
        controller.finish()
        #expect(controller.isCompleted && closed == 1)
        #expect(defaults.bool(forKey: OnboardingController.completedKey))
        controller.windowWillClose()
        #expect(handedOff == 1 && quit == 0)
    }

    @Test("Closing before the last button quits Trail; after it, or reopened once concluded, it only closes")
    func closeEndsAppOnlyBeforeConcluding() throws {
        #expect(OnboardingController.closeEndsApp(completed: false))
        #expect(!OnboardingController.closeEndsApp(completed: true))
        let suite = "onboarding-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = OnboardingController(
            defaults: defaults, presentation: OnboardingPresentation(steps: [.intro, .mac, .done])
        )
        var handedOff = 0
        var quit = 0
        controller.onFinish = { handedOff += 1 }
        controller.onQuit = { quit += 1 }
        // ⌘Q only counts while the window is on screen.
        #expect(!controller.quitEndsApp)
        controller.windowIsOpen = true
        #expect(controller.quitEndsApp)
        // Closed by the X, even on the last page: not concluded, so Trail quits and nothing is handed off.
        controller.next(); controller.next()
        #expect(controller.isLast)
        controller.windowWillClose()
        #expect(quit == 1 && handedOff == 0 && !controller.isCompleted && !controller.windowIsOpen)
        // The last button, then the close it causes: the hand-off.
        controller.windowIsOpen = true
        controller.close = {}
        controller.finish()
        #expect(!controller.quitEndsApp)
        controller.windowWillClose()
        #expect(quit == 1 && handedOff == 1 && controller.isCompleted)
        // Reopened (Help › Welcome to Trail) once concluded: closing again is only a close.
        controller.windowIsOpen = true
        #expect(!controller.quitEndsApp)
    }

    @Test("Next and back move the index; closing before the end leaves the setup pending")
    func navigation() throws {
        let suite = "onboarding-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = OnboardingController(
            defaults: defaults, presentation: OnboardingPresentation(steps: [.intro, .mac, .done])
        )
        controller.next()
        // No Back to the intro (it is a welcome, not a step).
        #expect(controller.current == .mac && !controller.goingBack && !controller.canGoBack)
        controller.back()
        #expect(controller.current == .intro && controller.goingBack)
        controller.windowWillClose()
        #expect(!controller.isCompleted)
        controller.next(); controller.next()
        #expect(controller.isLast)
        // The X on the last page is not the button: still not concluded.
        controller.windowWillClose()
        #expect(!controller.isCompleted)
        controller.next()
        #expect(controller.isCompleted)
        controller.restartFromIntro()
        #expect(controller.current == .intro)
    }

    // MARK: This Mac

    private static func entry(
        _ platform: DevicePlatform, _ status: TrailPlatformSetupStatus, reason: TrailPlatformSetupReason? = nil,
        download: Int64? = nil, blockedBy: TrailPlatformSetupBlock? = nil, live: Bool = false, finished: Bool = false
    ) -> TrailPlatformSetupEntry {
        let job = (live || finished) ? TrailPlatformSetupJob(
            id: "job", platform: platform, steps: [.download], phase: .downloading,
            outcome: finished ? .cancelled : nil, startedAt: Date(), updatedAt: Date()
        ) : nil
        return TrailPlatformSetupEntry(
            platform: platform, status: status, reason: reason,
            plan: download.map { [TrailPlatformSetupStep(kind: .download, downloadBytes: $0, blockedBy: blockedBy)] } ?? [],
            job: job
        )
    }

    private static func snapshot(_ entries: TrailPlatformSetupEntry...) -> TrailPlatformSetupSnapshot {
        TrailPlatformSetupSnapshot(platforms: entries, disk: TrailPlatformSetupDisk(freeBytes: 1, volume: "/"))
    }

    @Test("Continue waits for a platform that is ready or running, never for a download to end")
    func hasStarted() {
        let idle = Self.snapshot(Self.entry(.ios, .needsAction, reason: .runtimeMissing, download: 8),
                                 Self.entry(.android, .needsAction, reason: .toolsMissing, download: 2))
        #expect(!OnboardingPresentation.hasStarted(snapshot: idle))
        #expect(!OnboardingPresentation.hasStarted(snapshot: nil))
        // A job just started: that is enough (it is not finished).
        let running = Self.snapshot(Self.entry(.ios, .needsAction, reason: .runtimeMissing, download: 8, live: true),
                                    Self.entry(.android, .needsAction, reason: .toolsMissing, download: 2))
        #expect(OnboardingPresentation.hasStarted(snapshot: running))
        // A job that ended (cancelled) is not a start.
        let ended = Self.snapshot(Self.entry(.ios, .needsAction, reason: .runtimeMissing, download: 8, finished: true),
                                  Self.entry(.android, .checking))
        #expect(!OnboardingPresentation.hasStarted(snapshot: ended))
        let ready = Self.snapshot(Self.entry(.ios, .ready), Self.entry(.android, .needsAction, reason: .toolsMissing))
        #expect(OnboardingPresentation.hasStarted(snapshot: ready))
        // A skipped platform does not count, ready or running.
        #expect(!OnboardingPresentation.hasStarted(snapshot: ready, skipped: [.ios]))
        #expect(!OnboardingPresentation.hasStarted(snapshot: running, skipped: [.ios]))
        #expect(OnboardingPresentation.hasStarted(snapshot: running, skipped: [.android]))
    }

    @Test("The total to download sums the plans of the platforms in use, not Xcode-blocked, ready or skipped")
    func downloadTotal() {
        let both = Self.snapshot(Self.entry(.ios, .needsAction, reason: .runtimeMissing, download: 8_300_000_000),
                                 Self.entry(.android, .needsAction, reason: .toolsMissing, download: 2_300_000_000))
        #expect(OnboardingPresentation.downloadBytes(snapshot: both) == 10_600_000_000)
        #expect(OnboardingPresentation.downloadBytes(snapshot: both, skipped: [.android]) == 8_300_000_000)
        #expect(OnboardingPresentation.downloadBytes(snapshot: both, skipped: [.ios, .android]) == 0)
        #expect(OnboardingPresentation.downloadBytes(snapshot: nil) == 0)
        let noXcode = Self.snapshot(Self.entry(.ios, .needsAction, reason: .xcodeNotInstalled, download: 8_300_000_000),
                                    Self.entry(.android, .ready))
        #expect(OnboardingPresentation.downloadBytes(snapshot: noXcode) == 0)
        let blocked = Self.snapshot(Self.entry(
            .ios, .needsAction, reason: .runtimeMissing, download: 8_300_000_000,
            blockedBy: .toolchain(reason: .xcodeUnsupported)
        ))
        #expect(OnboardingPresentation.downloadBytes(snapshot: blocked) == 0)
    }

    @Test("Set Up Later is offered while something is missing and nothing runs")
    func canSkip() {
        #expect(OnboardingPresentation.canSkip(Self.entry(.ios, .needsAction, reason: .runtimeMissing)))
        #expect(OnboardingPresentation.canSkip(Self.entry(.android, .checking)))
        #expect(OnboardingPresentation.canSkip(Self.entry(.ios, .needsAction, finished: true)))
        #expect(!OnboardingPresentation.canSkip(Self.entry(.ios, .ready)))
        #expect(!OnboardingPresentation.canSkip(Self.entry(.android, .needsAction, live: true)))
    }

    #if DEBUG
    @Test("Debug builds keep the onboarding in one domain shared by every worktree")
    func debugSharesOneDomain() {
        #expect(OnboardingController.storedDefaults !== UserDefaults.standard)
        #expect(OnboardingController.debugSuite != Bundle.main.bundleIdentifier)
    }
    #endif

    @Test("Skipping and undoing are persisted; a live job on a skipped platform undoes the skip")
    func skippedPlatforms() throws {
        let suite = "onboarding-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = OnboardingController(defaults: defaults)
        #expect(controller.skipped.isEmpty)
        controller.skip(.ios)
        controller.skip(.android)
        #expect(controller.skipped == [.ios, .android])
        // Another launch reads what was stored.
        #expect(OnboardingController(defaults: defaults).skipped == [.ios, .android])
        controller.unskip(.ios)
        #expect(controller.skipped == [.android])
        #expect(OnboardingController(defaults: defaults).skipped == [.android])
        // A job on a platform that is not skipped changes nothing.
        controller.reconcile(liveJobs: [.ios])
        #expect(controller.skipped == [.android])
        // A job on the skipped one brings it back, and the defaults follow.
        controller.reconcile(liveJobs: [.android])
        #expect(controller.skipped.isEmpty)
        #expect(OnboardingController(defaults: defaults).skipped.isEmpty)
    }

    private static func snapshot(
        ios: TrailPlatformSetupStatus, iosDevice: String?, android: TrailPlatformSetupStatus
    ) -> TrailPlatformSetupSnapshot {
        TrailPlatformSetupSnapshot(
            platforms: [
                TrailPlatformSetupEntry(
                    platform: .ios, status: ios, device: iosDevice.map { TrailPlatformSetupDevice(name: $0, exists: true) }
                ),
                TrailPlatformSetupEntry(platform: .android, status: android),
            ],
            disk: TrailPlatformSetupDisk(freeBytes: 1, volume: "/")
        )
    }

    private static func device(
        _ id: String, _ name: String, _ platform: DesktopDevicePlatform, state: DesktopDeviceState = .stopped
    ) -> DesktopDevice {
        DesktopDevice(
            id: id, reference: id, platform: platform, name: name, runtime: nil,
            state: state, readiness: .notProbed, diagnosticCode: nil
        )
    }
}
