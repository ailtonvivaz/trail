import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Platform setup facts")
struct PlatformSetupFactsTests {
    private typealias Fact = PlatformSetupFact
    private typealias Content = PlatformSetupFact.Content

    // Interpolated keys are built with a variable, as the code does ("%@" in the key).
    private static let minimum = "26.2"
    private static let systemName = "Android 16"

    private static func job(
        _ platform: DevicePlatform, _ phase: TrailPlatformSetupPhase, outcome: TrailPlatformSetupOutcome? = nil
    ) -> TrailPlatformSetupJob {
        TrailPlatformSetupJob(
            id: "job", platform: platform, steps: [.download], phase: phase, outcome: outcome,
            startedAt: Date(), updatedAt: Date()
        )
    }

    // MARK: iOS

    private static let iosSystem = TrailPlatformSystem(name: "iOS", version: "27.2", installed: true)
    private static let iosDevice = TrailPlatformSetupDevice(name: "iPhone 18 Pro", exists: true)
    private static let xcode = TrailPlatformToolchain(
        name: "Xcode", version: "27.2", path: "/Applications/Xcode.app/Contents/Developer", minimumVersion: "26.2"
    )

    private static func ios(
        _ status: TrailPlatformSetupStatus = .needsAction, reason: TrailPlatformSetupReason? = nil,
        toolchain: TrailPlatformToolchain? = xcode, system: TrailPlatformSystem? = iosSystem,
        device: TrailPlatformSetupDevice? = iosDevice, job: TrailPlatformSetupJob? = nil
    ) -> [PlatformSetupFact] {
        PlatformSetupFacts.make(entry: TrailPlatformSetupEntry(
            platform: .ios, status: status, reason: reason, toolchain: toolchain, system: system,
            device: device, job: job
        ))
    }

    private static func notInstalled(_ system: TrailPlatformSystem) -> TrailPlatformSystem {
        var copy = system
        copy.installed = false
        return copy
    }

    private static func missingDevice(_ name: String = "iPhone 18 Pro") -> TrailPlatformSetupDevice {
        TrailPlatformSetupDevice(name: name, exists: false)
    }

    @Test("iOS ready: Xcode with its app path, the system installed, the device ready")
    func iosReady() {
        #expect(Self.ios(.ready) == [
            Fact(status: .found, title: .verbatim("Xcode 27.2"), value: .path("/Applications/Xcode.app")),
            Fact(status: .found, title: .verbatim("iOS 27.2"), value: .localized("onboarding.fact.value.installed")),
            Fact(status: .found, title: .verbatim("iPhone 18 Pro"), value: .localized("onboarding.fact.value.ready")),
        ])
    }

    @Test("iOS without Xcode, with an old Xcode, or never opened: Xcode asks the person, the rest waits")
    func iosXcodeReasons() {
        let after = Content.localized("onboarding.fact.value.after_xcode")
        let notInstalled = Self.ios(reason: .xcodeNotInstalled, toolchain: nil, system: nil, device: nil)
        #expect(notInstalled == [
            Fact(status: .attention, title: .verbatim("Xcode"), value: .localized("onboarding.fact.value.get_from_app_store")),
            Fact(status: .blocked, title: .localized("onboarding.fact.title.system.ios"), value: after),
            Fact(status: .blocked, title: .localized("onboarding.fact.title.simulator"), value: after),
        ])
        let old = TrailPlatformToolchain(name: "Xcode", version: "26.1", minimumVersion: "26.2")
        let unsupported = Self.ios(reason: .xcodeUnsupported, toolchain: old)
        #expect(unsupported.map(\.status) == [.attention, .blocked, .blocked])
        #expect(unsupported[0] == Fact(
            status: .attention, title: .verbatim("Xcode 26.1"), value: .localized("onboarding.fact.value.needs_version \(Self.minimum)")
        ))
        let firstLaunch = Self.ios(reason: .xcodeNeedsFirstLaunch)
        #expect(firstLaunch.map(\.status) == [.attention, .blocked, .blocked])
        #expect(firstLaunch[0] == Fact(
            status: .attention, title: .verbatim("Xcode 27.2"), value: .localized("onboarding.fact.value.open_once")
        ))
        // The plan's blocked toolchain wins over the entry's reason, as in the row.
        let viaPlan = PlatformSetupFacts.make(entry: TrailPlatformSetupEntry(
            platform: .ios, status: .needsAction, reason: .runtimeMissing, toolchain: old,
            plan: [TrailPlatformSetupStep(kind: .download, blockedBy: .toolchain(reason: .xcodeUnsupported))]
        ))
        #expect(viaPlan.map(\.status) == [.attention, .blocked, .blocked])
    }

    @Test("iOS system missing, device missing, and the device being created")
    func iosSetupReasons() {
        let runtimeMissing = Self.ios(reason: .runtimeMissing, system: Self.notInstalled(Self.iosSystem), device: Self.missingDevice())
        #expect(runtimeMissing.map(\.status) == [.found, .missing, .missing])
        #expect(runtimeMissing[1].value == .localized("onboarding.fact.value.not_downloaded"))
        #expect(runtimeMissing[2].value == .localized("onboarding.fact.value.created_last"))
        let deviceMissing = Self.ios(reason: .deviceMissing, device: Self.missingDevice())
        #expect(deviceMissing.map(\.status) == [.found, .found, .missing])
        #expect(deviceMissing[1].value == .localized("onboarding.fact.value.installed"))
        #expect(deviceMissing[2].value == .localized("onboarding.fact.value.not_created"))
        let creating = Self.ios(reason: .deviceMissing, device: Self.missingDevice(), job: Self.job(.ios, .creating))
        #expect(creating.map(\.status) == [.found, .found, .working])
        #expect(creating[2].value == .localized("onboarding.fact.value.creating"))
    }

    @Test("iOS job phases: downloading and installing mark the system as working, the device waits")
    func iosJobPhases() {
        let notThere = Self.notInstalled(Self.iosSystem)
        for phase in [TrailPlatformSetupPhase.preparing, .downloading, .waitingNetwork, .stalled] {
            let facts = Self.ios(
                reason: .runtimeMissing, system: notThere, device: Self.missingDevice(), job: Self.job(.ios, phase)
            )
            #expect(facts.map(\.status) == [.found, .working, .missing], "\(phase)")
            #expect(facts[1].value == .localized("onboarding.fact.value.downloading"), "\(phase)")
        }
        let installing = Self.ios(
            reason: .runtimeMissing, system: notThere, device: Self.missingDevice(), job: Self.job(.ios, .installing)
        )
        #expect(installing[1] == Fact(
            status: .working, title: .verbatim("iOS 27.2"), value: .localized("onboarding.fact.value.installing")
        ))
        // A job that ended is not running: the system is simply not downloaded.
        let ended = Self.ios(
            reason: .runtimeMissing, system: notThere, device: Self.missingDevice(),
            job: Self.job(.ios, .downloading, outcome: .failed(.network))
        )
        #expect(ended.map(\.status) == [.found, .missing, .missing])
    }

    @Test("iOS checking with nothing known yet says so, and an unsupported platform has no facts")
    func iosChecking() {
        let checking = Self.ios(.checking, toolchain: nil, system: nil, device: nil)
        #expect(checking.count == 3)
        #expect(checking.allSatisfy { $0.value == .localized("platform_setup.checking") })
        #expect(Self.ios(.unsupported).isEmpty)
    }

    // MARK: Android

    private static let androidSystem = TrailPlatformSystem(name: "Android", version: "16", installed: true)
    private static let pixel = TrailPlatformSetupDevice(name: "Pixel 9", exists: true)

    private static func step(_ component: String, bytes: Int64 = 1) -> TrailPlatformSetupStep {
        TrailPlatformSetupStep(kind: .download, downloadBytes: bytes, component: component)
    }

    private static func android(
        _ status: TrailPlatformSetupStatus = .needsAction, reason: TrailPlatformSetupReason? = nil,
        plan: [TrailPlatformSetupStep] = [], system: TrailPlatformSystem? = androidSystem,
        device: TrailPlatformSetupDevice? = pixel, job: TrailPlatformSetupJob? = nil
    ) -> [PlatformSetupFact] {
        PlatformSetupFacts.make(entry: TrailPlatformSetupEntry(
            platform: .android, status: status, reason: reason, system: system, device: device, plan: plan, job: job
        ))
    }

    private static let image = "system-images;android-36;google_apis;arm64-v8a"

    @Test("Android ready: adb, emulator and system, device, all found")
    func androidReady() {
        #expect(Self.android(.ready) == [
            Fact(status: .found, title: .verbatim("adb"), value: .localized("onboarding.fact.value.installed")),
            Fact(
                status: .found, title: .localized("onboarding.fact.title.emulator_and_system \(Self.systemName)"),
                value: .localized("onboarding.fact.value.installed")
            ),
            Fact(status: .found, title: .verbatim("Pixel 9"), value: .localized("onboarding.fact.value.ready")),
        ])
    }

    @Test("Android ready with the adb path in `components`: adb shows the path in use, Installed without one")
    func androidAdbPath() {
        func facts(_ components: [TrailPlatformComponent]) -> [PlatformSetupFact] {
            PlatformSetupFacts.make(entry: TrailPlatformSetupEntry(
                platform: .android, status: .ready, plan: [], components: components
            ))
        }
        #expect(facts([TrailPlatformComponent(
            id: "platform-tools", installed: true, version: "37.0.1", path: "/opt/homebrew/bin/adb"
        )]).first == Fact(status: .found, title: .verbatim("adb"), value: .path("/opt/homebrew/bin/adb")))
        #expect(facts([]).first == Fact(
            status: .found, title: .verbatim("adb"), value: .localized("onboarding.fact.value.installed")))
    }

    @Test("Android with nothing: every piece of the plan is not downloaded, the device is created last")
    func androidToolsMissing() {
        let facts = Self.android(
            reason: .toolsMissing, plan: [Self.step("platform-tools"), Self.step("emulator"), Self.step(Self.image)],
            device: Self.missingDevice("Pixel 9")
        )
        #expect(facts.map(\.status) == [.missing, .missing, .missing])
        #expect(facts[0].value == .localized("onboarding.fact.value.not_downloaded"))
        #expect(facts[1].title == .localized("onboarding.fact.title.emulator_and_system \(Self.systemName)"))
        #expect(facts[2].value == .localized("onboarding.fact.value.created_last"))
    }

    @Test("Android with an SDK that has adb but no emulator: adb is installed, the emulator is not")
    func androidSdkWithoutEmulator() {
        let facts = Self.android(
            reason: .toolsMissing, plan: [Self.step("emulator"), Self.step(Self.image)], device: Self.missingDevice("Pixel 9")
        )
        #expect(facts.map(\.status) == [.found, .missing, .missing])
    }

    @Test("Android: the system image missing, the emulator outdated, the device missing")
    func androidReasons() {
        let image = Self.android(
            reason: .runtimeMissing, plan: [Self.step(Self.image)], system: TrailPlatformSystem(name: "Android", version: "16", installed: false),
            device: Self.missingDevice("Pixel 9")
        )
        #expect(image.map(\.status) == [.found, .missing, .missing])
        #expect(image[1].title == .verbatim("Android 16"))
        let outdated = Self.android(reason: .toolsOutdated, plan: [Self.step("emulator")], device: Self.missingDevice("Pixel 9"))
        #expect(outdated[1] == Fact(
            status: .missing, title: .localized("onboarding.fact.title.emulator"),
            value: .localized("onboarding.fact.value.update_for \(Self.systemName)")
        ))
        let deviceMissing = Self.android(reason: .deviceMissing, device: Self.missingDevice("Pixel 9"))
        #expect(deviceMissing.map(\.status) == [.found, .found, .missing])
        #expect(deviceMissing[2].value == .localized("onboarding.fact.value.not_created"))
    }

    @Test("Android job phases: downloading and installing work on the pieces left, creating works on the device")
    func androidJobPhases() {
        let plan = [Self.step("platform-tools"), Self.step("emulator"), Self.step(Self.image)]
        let downloading = Self.android(
            reason: .toolsMissing, plan: plan, device: Self.missingDevice("Pixel 9"), job: Self.job(.android, .downloading)
        )
        #expect(downloading.map(\.status) == [.working, .working, .missing])
        #expect(downloading[1].value == .localized("onboarding.fact.value.downloading"))
        // Part of the plan done: adb is installed, the emulator still downloads.
        let later = Self.android(
            reason: .toolsMissing, plan: [Self.step("emulator"), Self.step(Self.image)],
            device: Self.missingDevice("Pixel 9"), job: Self.job(.android, .installing)
        )
        #expect(later.map(\.status) == [.found, .working, .missing])
        #expect(later[1].value == .localized("onboarding.fact.value.installing"))
        let creating = Self.android(
            reason: .deviceMissing, device: Self.missingDevice("Pixel 9"), job: Self.job(.android, .creating)
        )
        #expect(creating.map(\.status) == [.found, .found, .working])
        #expect(creating[2].value == .localized("onboarding.fact.value.creating"))
        // A cancelled job is not running.
        let ended = Self.android(
            reason: .toolsMissing, plan: plan, device: Self.missingDevice("Pixel 9"),
            job: Self.job(.android, .downloading, outcome: .cancelled)
        )
        #expect(ended.map(\.status) == [.missing, .missing, .missing])
    }

    @Test("Android checking with no plan says so; the device keeps its fallback title when unnamed")
    func androidChecking() {
        let checking = Self.android(.checking, system: nil, device: nil)
        #expect(checking.allSatisfy { $0.value == .localized("platform_setup.checking") })
        let unnamed = Self.android(.ready, system: nil, device: nil)
        #expect(unnamed[1].title == .localized("onboarding.fact.title.emulator"))
        #expect(unnamed[2].title == .localized("onboarding.fact.title.emulator"))
    }
}
