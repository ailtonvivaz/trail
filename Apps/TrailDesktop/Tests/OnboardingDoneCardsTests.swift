import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

/// The cards of the onboarding's last page (`OnboardingPresentation.doneCards`) and the downloads the
/// footer follows: pure values over the pushed state, no window.
@MainActor
@Suite("Onboarding done cards")
struct OnboardingDoneCardsTests {
    private typealias Card = OnboardingPresentation.DoneCard

    // MARK: Fixtures

    private enum Job {
        case none
        case running
        case ended(TrailPlatformSetupOutcome)
    }

    private static func job(_ platform: DevicePlatform, outcome: TrailPlatformSetupOutcome?) -> TrailPlatformSetupJob {
        TrailPlatformSetupJob(
            id: "job", platform: platform, steps: [.download], phase: .downloading,
            outcome: outcome, startedAt: Date(), updatedAt: Date()
        )
    }

    private static func entry(
        _ platform: DevicePlatform, _ status: TrailPlatformSetupStatus, device: String? = nil,
        job: Job = .none
    ) -> TrailPlatformSetupEntry {
        let setupJob: TrailPlatformSetupJob? = switch job {
        case .none: nil
        case .running: Self.job(platform, outcome: nil)
        case let .ended(outcome): Self.job(platform, outcome: outcome)
        }
        return TrailPlatformSetupEntry(
            platform: platform, status: status, reason: status == .needsAction ? .runtimeMissing : nil,
            device: device.map { TrailPlatformSetupDevice(name: $0, exists: true) },
            plan: status == .ready ? [] : [TrailPlatformSetupStep(kind: .download, downloadBytes: 1_000)],
            job: setupJob
        )
    }

    private static func snapshot(_ entries: TrailPlatformSetupEntry...) -> TrailPlatformSetupSnapshot {
        TrailPlatformSetupSnapshot(platforms: entries, disk: TrailPlatformSetupDisk(freeBytes: 1, volume: "/"))
    }

    private static let noPhone = OnboardingPhoneCard(
        identity: "none", title: .generic, symbol: "cable.connector", tone: .secondary, detail: "onboarding.phone.detail_none"
    )

    private static func readyPhone(_ id: String) -> OnboardingPhoneCard {
        OnboardingPhoneCard(
            identity: "ready", title: .device("Moto"), symbol: "checkmark.circle.fill", tone: .ready,
            detail: "onboarding.phone.ready", isReady: true, readyDeviceID: id
        )
    }

    private static func agent(
        _ kind: DesktopAgentKind, detected: Bool, connected: Bool
    ) -> DesktopAgentIntegrationSnapshot {
        DesktopAgentIntegrationSnapshot(
            agent: kind, mcpState: connected ? .registered : .notRegistered, skillState: .notInstalled, isDetected: detected
        )
    }

    private static func cards(
        _ snapshot: TrailPlatformSetupSnapshot?, skipped: Set<DevicePlatform> = [],
        fractions: [DevicePlatform: Double] = [:], phone: OnboardingPhoneCard = noPhone,
        devices: [DesktopDevice] = [], agents: [DesktopAgentIntegrationSnapshot] = []
    ) -> [Card] {
        OnboardingPresentation.doneCards(
            snapshot: snapshot,
            progress: { platform in fractions[platform].map { PlatformSetupController.Progress(bytesDone: 0, fraction: $0) } },
            skipped: skipped, phone: phone, devices: devices, agents: agents
        )
    }

    // MARK: Platforms

    private static func device(
        _ id: String, _ platform: DesktopDevicePlatform, physical: Bool = false
    ) -> DesktopDevice {
        DesktopDevice(
            id: id, reference: id, platform: platform, name: id, runtime: nil,
            state: .started, readiness: .notProbed, diagnosticCode: nil, isPhysical: physical,
            presence: physical ? .connected : nil
        )
    }

    @Test("A ready platform is a ready card with how many simulators or emulators it has, iOS before Android")
    func ready() {
        let snapshot = Self.snapshot(
            Self.entry(.android, .ready, device: "Pixel 9"), Self.entry(.ios, .ready, device: "iPhone 18 Pro")
        )
        #expect(Self.cards(snapshot).map(\.id) == ["platform.ios", "platform.android"])
        let devices = [
            Self.device("sim1", .iOS), Self.device("sim2", .iOS), Self.device("emu1", .android),
            Self.device("iphone", .iOS, physical: true), Self.device("moto", .android, physical: true),
        ]
        #expect(Self.cards(snapshot, devices: devices) == [
            .platform(.ios, deviceCount: 2, physicalCount: 0, state: .ready),
            .platform(.android, deviceCount: 1, physicalCount: 0, state: .ready),
        ])
    }

    @Test("A platform with a job running is a downloading card: the fraction when there is one, none while it prepares")
    func downloading() {
        let snapshot = Self.snapshot(
            Self.entry(.ios, .needsAction, job: .running), Self.entry(.android, .needsAction, job: .running)
        )
        #expect(Self.cards(snapshot, fractions: [.ios: 0.42]) == [
            .platform(.ios, deviceCount: 0, physicalCount: 0, state: .downloading(fraction: 0.42)),
            .platform(.android, deviceCount: 0, physicalCount: 0, state: .downloading(fraction: nil)),
        ])
    }

    @Test("A platform whose last job failed is a failed card (Try Again), never a Get")
    func failed() {
        let snapshot = Self.snapshot(
            Self.entry(.ios, .needsAction, job: .ended(.failed(.network))), Self.entry(.android, .ready, device: "Pixel 9")
        )
        #expect(Self.cards(snapshot) == [
            .platform(.ios, deviceCount: 0, physicalCount: 0, state: .failed),
            .platform(.android, deviceCount: 0, physicalCount: 0, state: .ready),
        ])
    }

    @Test("A platform that was skipped, not started or only cancelled has no card, ready or not")
    func skippedOrIdleHasNoCard() {
        let idle = Self.snapshot(
            Self.entry(.ios, .needsAction), Self.entry(.android, .needsAction, job: .ended(.cancelled))
        )
        #expect(Self.cards(idle).isEmpty)
        #expect(Self.cards(nil).isEmpty)
        let running = Self.snapshot(Self.entry(.ios, .needsAction, job: .running), Self.entry(.android, .ready))
        #expect(Self.cards(running, skipped: [.ios, .android]).isEmpty)
        #expect(Self.cards(running, skipped: [.ios]).map(\.id) == ["platform.android"])
    }

    @Test("The footer follows the platforms with a job running that were not left for later")
    func downloadingPlatforms() {
        let snapshot = Self.snapshot(
            Self.entry(.ios, .needsAction, job: .running), Self.entry(.android, .needsAction, job: .ended(.cancelled))
        )
        #expect(OnboardingPresentation.downloading(snapshot: snapshot) == [.ios])
        #expect(OnboardingPresentation.downloading(snapshot: snapshot, skipped: [.ios]).isEmpty)
        #expect(OnboardingPresentation.downloading(snapshot: nil).isEmpty)
    }

    // MARK: Device on the cable and agents

    @Test("The device on the cable joins its platform's card, ready or not; it never has a card of its own")
    func phone() {
        let moto = DesktopDevice(
            id: "android:usb", reference: "android:usb", platform: .android, name: "Moto", runtime: nil,
            state: .started, readiness: .notProbed, diagnosticCode: nil, isPhysical: true, presence: .connected
        )
        // Alone: the Android card exists for it, with its status Ready and no simulator count.
        #expect(Self.cards(nil, phone: Self.readyPhone("android:usb"), devices: [moto])
            == [.platform(.android, deviceCount: 0, physicalCount: 1, state: .ready)])
        // The platform skipped: the device still shows.
        let skipped = Self.snapshot(Self.entry(.android, .ready, device: "Pixel 9"))
        #expect(Self.cards(skipped, skipped: [.android], phone: Self.readyPhone("android:usb"), devices: [moto])
            == [.platform(.android, deviceCount: 0, physicalCount: 1, state: .ready)])
        // With the platform active: its own status (here downloading) and the device counted in it.
        let running = Self.snapshot(Self.entry(.android, .needsAction, job: .running))
        #expect(Self.cards(running, phone: Self.readyPhone("android:usb"), devices: [moto])
            == [.platform(.android, deviceCount: 0, physicalCount: 1, state: .downloading(fraction: nil))])
        // Ready platform: simulators or emulators and the device on the cable together.
        let ready = Self.snapshot(Self.entry(.android, .ready, device: "Pixel 9"))
        #expect(Self.cards(ready, phone: Self.readyPhone("android:usb"), devices: [moto, Self.device("emu1", .android)])
            == [.platform(.android, deviceCount: 1, physicalCount: 1, state: .ready)])
        #expect(Self.cards(nil, phone: Self.noPhone, devices: [moto]).isEmpty)
        #expect(Self.cards(nil, phone: Self.readyPhone("android:gone"), devices: [moto]).isEmpty)
    }

    @Test("Agents have a card when one was found: the connected ones, or none connected")
    func agents() {
        let none = [Self.agent(.claudeCode, detected: false, connected: true)]
        #expect(Self.cards(nil, agents: none).isEmpty)
        let found = [Self.agent(.claudeCode, detected: true, connected: false), Self.agent(.codex, detected: false, connected: false)]
        #expect(Self.cards(nil, agents: found) == [.agents(connected: [])])
        let connected = [Self.agent(.claudeCode, detected: true, connected: true), Self.agent(.codex, detected: true, connected: false)]
        #expect(Self.cards(nil, agents: connected) == [.agents(connected: [.claudeCode])])
    }

    @Test("At most three cards, in order: iOS (with its iPhone), Android, the agents")
    func order() {
        let device = DesktopDevice(
            id: "ios:usb", reference: "ios:usb", platform: .iOS, name: "iPhone", runtime: nil,
            state: .started, readiness: .ready, diagnosticCode: nil, isPhysical: true, presence: .connected
        )
        let cards = Self.cards(
            Self.snapshot(Self.entry(.ios, .ready, device: "iPhone 18 Pro")), phone: Self.readyPhone("ios:usb"),
            devices: [device], agents: [Self.agent(.codex, detected: true, connected: true)]
        )
        #expect(cards.map(\.id) == ["platform.ios", "agents"])
        #expect(cards.first == .platform(.ios, deviceCount: 0, physicalCount: 1, state: .ready))
    }
}
