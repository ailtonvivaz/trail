import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@MainActor
@Suite("App instance engine")
struct InstanceEngineTests {
    private static func fact(
        installed: Bool = false, version: String? = nil, managed: Bool = false, offered: Bool = true
    ) -> TrailPlatformComponent {
        TrailPlatformComponent(
            id: "app-instance", installed: installed, version: version,
            distribution: offered ? TrailComponentDistribution(
                version: "2.0", source: "https://github.com/example/engine/releases/download/v2.0/engine.tar.gz",
                licenseID: "engine-2.0", downloadBytes: 10, managed: managed
            ) : nil
        )
    }

    private static func job(
        _ steps: [TrailPlatformSetupStepKind] = [.download], phase: TrailPlatformSetupPhase = .downloading,
        outcome: TrailPlatformSetupOutcome? = nil, component: String? = "app-instance"
    ) -> TrailPlatformSetupJob {
        TrailPlatformSetupJob(
            id: "job", platform: .android, steps: steps, phase: phase, outcome: outcome,
            startedAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0), component: component
        )
    }

    private static func entry(
        _ components: [TrailPlatformComponent], job: TrailPlatformSetupJob? = nil, engineJob: TrailPlatformSetupJob? = nil
    ) -> TrailPlatformSetupEntry {
        TrailPlatformSetupEntry(
            platform: .android, status: .needsAction, reason: .toolsMissing, job: job, components: components,
            componentJobs: engineJob.map { [$0] } ?? []
        )
    }

    private static func state(_ fact: TrailPlatformComponent, _ job: TrailPlatformSetupJob? = nil) -> InstanceEngine.State? {
        InstanceEngine(entry: entry([fact], engineJob: job))?.state
    }

    @Test("A copy is installed, missing, old, damaged or not offered; only one Trail installed can be removed")
    func restingStates() {
        #expect(InstanceEngine(entry: Self.entry([])) == nil)
        #expect(Self.state(Self.fact(offered: false)) == .unavailable)
        #expect(Self.state(Self.fact()) == .missing)
        #expect(Self.state(Self.fact(version: "1.0", managed: true)) == .outdated)
        #expect(Self.state(Self.fact(version: "2.0", managed: true)) == .damaged)
        #expect(Self.state(Self.fact(installed: true, version: "2.0", managed: true)) == .installed(removable: true))
        #expect(Self.state(Self.fact(installed: true, version: "2.0")) == .installed(removable: false))
    }

    @Test("The job says whether the engine is arriving, leaving or failed; a cancelled one leaves no trace")
    func jobStates() {
        let installed = Self.fact(installed: true, version: "2.0", managed: true)
        #expect(Self.state(Self.fact(), Self.job()) == .installing)
        #expect(Self.state(Self.fact(version: "1.0", managed: true), Self.job()) == .updating)
        #expect(Self.state(Self.fact(), Self.job(phase: .cancelling)) == .cancelling)
        #expect(Self.state(installed, Self.job([.remove], phase: .installing)) == .removing)
        #expect(Self.state(Self.fact(), Self.job(outcome: .failed(.network))) == .failed(.network))
        #expect(Self.state(Self.fact(), Self.job(outcome: .cancelled)) == .missing)
        #expect(Self.state(installed, Self.job([.remove], outcome: .failed(.tool))) == .installed(removable: true))
    }

    @Test("The release it comes from is the owner and project of the download")
    func repository() {
        #expect(InstanceEngine(entry: Self.entry([Self.fact()]))?.repository == "example/engine")
    }

    @Test("An engine's job is not the emulator's: its row keeps offering the setup, and Continue is available")
    func engineJobLeavesThePlatform() {
        let controller = PlatformSetupController()
        let disk = TrailPlatformSetupDisk(freeBytes: 1, volume: "/")
        controller.apply(.init(platforms: [Self.entry([Self.fact()], engineJob: Self.job())], disk: disk))
        #expect(controller.liveJobPlatforms.isEmpty)
        #expect(controller.engine(for: .android)?.state == .installing)
        #expect(!OnboardingPresentation.hasStarted(snapshot: controller.snapshot))
        #expect(OnboardingPresentation.hasStarted(snapshot: controller.snapshot, engineStarted: controller.hasStartedEngine))

        let both = Self.entry([Self.fact()], job: Self.job(component: nil), engineJob: Self.job())
        controller.apply(.init(platforms: [both], disk: disk))
        #expect(controller.liveJobPlatforms == [.android])
        #expect(controller.engine(for: .android)?.state == .installing)

        controller.apply(.init(platforms: [Self.entry([Self.fact()], job: Self.job(component: nil))], disk: disk))
        #expect(controller.liveJobPlatforms == [.android])
        #expect(controller.engine(for: .android)?.state == .missing)
        #expect(!controller.hasStartedEngine)
    }

    @Test("A removal that fails while the app watches says so, and what to do when copies are open", arguments: [
        (TrailPlatformSetupFailureClass.inUse, LocalizedStringResource("instance_engine.failed.remove.in_use")),
        (.disk, "instance_engine.failed.remove"),
    ])
    func failedRemoval(failure: TrailPlatformSetupFailureClass, notice: LocalizedStringResource) {
        let controller = PlatformSetupController()
        let disk = TrailPlatformSetupDisk(freeBytes: 1, volume: "/")
        let installed = Self.fact(installed: true, version: "2.0", managed: true)
        let failed = TrailPlatformSetupSnapshot(
            platforms: [Self.entry([installed], engineJob: Self.job([.remove], outcome: .failed(failure)))], disk: disk
        )
        // One found at launch is old news.
        controller.apply(failed)
        #expect(controller.engineNotices.isEmpty)
        controller.apply(.init(platforms: [Self.entry([installed], engineJob: Self.job([.remove]))], disk: disk))
        controller.apply(failed)
        #expect(controller.engineNotices[.android]?.key == notice.key)
    }

    @Test("With only an engine the last page shows its platform: preparing while it downloads, then ready")
    func doneCard() {
        func cards(_ fact: TrailPlatformComponent, _ job: TrailPlatformSetupJob?) -> [OnboardingPresentation.DoneCard] {
            let entry = Self.entry([fact], engineJob: job)
            return OnboardingPresentation.doneCards(
                snapshot: .init(platforms: [entry], disk: .init(freeBytes: 1, volume: "/")),
                engine: { $0 == .android ? InstanceEngine(entry: entry) : nil },
                phone: OnboardingDoneCardsTests.noPhone, devices: [], agents: []
            )
        }
        #expect(cards(Self.fact(), nil).isEmpty)
        #expect(cards(Self.fact(), Self.job()) == [
            .platform(.android, deviceCount: 0, physicalCount: 0, instances: true, state: .downloading(fraction: nil)),
        ])
        #expect(cards(Self.fact(installed: true, version: "2.0", managed: true), nil) == [
            .platform(.android, deviceCount: 0, physicalCount: 0, instances: true, state: .ready),
        ])
    }
}
