import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Onboarding physical device card")
struct OnboardingPhoneCardTests {
    private typealias Card = OnboardingPhoneCard
    private typealias Fact = PlatformSetupFact
    private typealias Check = DesktopReadinessCheck

    // MARK: Fixtures

    private static func device(
        _ platform: DesktopDevicePlatform, name: String = "My Device", runtime: String? = nil,
        minimum: Int? = nil, presence: DesktopDevicePresence = .connected, manufacturer: String? = nil
    ) -> DesktopDevice {
        DesktopDevice(
            id: "device-1", reference: "device-1", platform: platform, name: name, runtime: runtime,
            state: .stopped, readiness: .notProbed, diagnosticCode: nil, manufacturer: manufacturer,
            diagnosticMinimumVersion: minimum,
            isPhysical: true, presence: presence
        )
    }

    private static func probe(
        _ platform: DesktopDevicePlatform, _ checks: [Check]
    ) -> DesktopHostReadinessProbe {
        DesktopHostReadinessProbe(
            adapterID: "physical-\(platform)", platform: platform, status: .ready, availableDeviceCount: 1,
            diagnosticCode: nil, isPhysical: true,
            physicalDevices: [DesktopPhysicalDeviceReadiness(deviceID: "device-1", name: "My Device", checks: checks)]
        )
    }

    private static func check(_ code: String, _ status: DesktopReadinessCheckStatus) -> Check {
        Check(code: code, status: status)
    }

    private static let iosAllPassed = [
        check("pairing", .passed), check("os_version", .passed), check("developer_mode", .passed),
        check("developer_disk_image", .passed),
    ]

    private static func ios(
        _ checks: [Check], runtime: String? = "iOS 27.2", minimum: Int? = nil, xcodeMissing: Bool = false
    ) -> Card {
        Card.make(.init(
            devices: [device(.iOS, runtime: runtime, minimum: minimum)],
            probes: [probe(.iOS, checks)],
            iosEntry: TrailPlatformSetupEntry(
                platform: .ios, status: xcodeMissing ? .needsAction : .ready,
                reason: xcodeMissing ? .xcodeNotInstalled : nil
            ),
            androidEntry: nil
        ))
    }

    private static func android(
        _ checks: [Check], minimum: Int? = nil, entry: TrailPlatformSetupEntry? = nil, manufacturer: String? = nil
    ) -> Card {
        Card.make(.init(
            devices: [device(.android, minimum: minimum, manufacturer: manufacturer)], probes: [probe(.android, checks)],
            iosEntry: nil, androidEntry: entry
        ))
    }

    private static let androidReadyChecks = [
        check("adb_authorization", .passed), check("os_version", .passed), check("input_injection", .passed),
    ]

    private static func key(_ resource: LocalizedStringResource) -> String { resource.key }

    private static func facts(_ card: Card) -> [String] {
        card.facts.map { fact in
            func text(_ content: Fact.Content) -> String {
                switch content {
                case let .localized(resource): resource.key
                case let .verbatim(string), let .path(string): string
                }
            }
            return "\(fact.status):\(text(fact.title))=\(text(fact.value))"
        }
    }

    // MARK: The daemon's checks reach the app

    @Test("The mapping keeps every check, in order, with its status; the attention code is the first that did not pass")
    func mappingKeepsEveryCheck() {
        func wire(_ code: String, _ status: ReadinessCheckStatus) -> ReadinessCheck {
            ReadinessCheck(code: code, status: status)
        }
        let report = HostReadinessReport(
            canUseTrail: true,
            probes: [HostReadinessProbe(
                adapterID: "ios-physical", platform: .ios, status: .ready, availableDeviceCount: 1, diagnostic: nil,
                environment: .physical,
                physicalDevices: [PhysicalDeviceReadiness(deviceID: "device-1", name: "My Device", checks: [
                    wire("pairing", .passed), wire("os_version", .passed), wire("developer_mode", .blocked),
                    wire("developer_disk_image", .unknown), wire("lock", .attention),
                ])]
            )],
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "c")
        )
        let readiness = TrailDesktopService.hostReadiness(report).probes[0].physicalDevices[0]
        #expect(readiness.checks == [
            Check(code: "pairing", status: .passed), Check(code: "os_version", status: .passed),
            Check(code: "developer_mode", status: .blocked), Check(code: "developer_disk_image", status: .unknown),
            Check(code: "lock", status: .attention),
        ])
        #expect(readiness.attentionCode == "developer_mode")
        #expect(!readiness.ok)
        #expect(readiness.status(of: "lock") == .attention)
        #expect(readiness.status(of: "adb_authorization") == nil)
    }

    @Test("Every check passed: no attention code, the device is ok")
    func allPassedIsOk() {
        let readiness = DesktopPhysicalDeviceReadiness(
            deviceID: "d", name: "n", checks: Self.iosAllPassed
        )
        #expect(readiness.attentionCode == nil && readiness.ok)
    }

    // MARK: No device

    @Test("No device on a cable: the generic card with the way to turn on USB debugging")
    func noDevice() {
        let card = Card.make(.init(devices: [], probes: [], iosEntry: nil, androidEntry: nil))
        #expect(card.identity == "none" && card.title == .generic && card.tone == .secondary)
        #expect(Self.key(card.detail) == "onboarding.phone.detail_none")
        #expect(card.button?.help == .usbDebugging)
        #expect(card.facts.isEmpty && !card.isReady && !card.waiting)
    }

    @Test("A device that is gone, or not physical, leaves the generic card")
    func disconnectedOrVirtual() {
        let gone = Card.make(.init(
            devices: [Self.device(.iOS, presence: .disconnected)], probes: [], iosEntry: nil, androidEntry: nil
        ))
        #expect(gone.identity == "none")
        let simulator = DesktopDevice(
            id: "sim", reference: "sim", platform: .iOS, name: "iPhone", runtime: nil, state: .started,
            readiness: .ready, diagnosticCode: nil
        )
        #expect(Card.make(.init(devices: [simulator], probes: [], iosEntry: nil, androidEntry: nil)).identity == "none")
    }

    // MARK: iPhone, one test per mock state (OBPhysical)

    @Test("iPhone that has not trusted this Mac: waits on the device, the rest after Trust")
    func iphoneUntrusted() {
        let card = Self.ios([Self.check("pairing", .blocked)])
        #expect(card.identity == "untrusted" && card.waiting && card.tone == .attention && card.button == nil)
        #expect(Self.key(card.detail) == "onboarding.phone.detail.trust")
        #expect(card.title == .device("My Device"))
        #expect(Self.facts(card) == [
            "attention:onboarding.phone.fact.trust=onboarding.phone.value.waiting_device",
            "blocked:onboarding.phone.fact.developer_mode=onboarding.phone.value.after_trust",
            "blocked:onboarding.phone.fact.developer_disk_image=onboarding.phone.value.after_trust",
        ])
    }

    @Test("iPhone with Developer Mode off: one step with the help button, never turned on by Trail")
    func iphoneDeveloperMode() {
        let card = Self.ios([
            Self.check("pairing", .passed), Self.check("os_version", .passed),
            Self.check("developer_mode", .blocked), Self.check("developer_disk_image", .passed),
        ])
        #expect(card.identity == "developer_mode" && !card.waiting && !card.isReady)
        #expect(Self.key(card.detail) == "onboarding.phone.detail.developer_mode")
        #expect(card.button?.help == .developerMode)
        #expect(Self.key(card.button!.title) == "onboarding.phone.how_to_turn_on")
        #expect(Self.facts(card) == [
            "found:onboarding.phone.fact.trust=onboarding.phone.value.done",
            "attention:onboarding.phone.fact.developer_mode=onboarding.phone.value.mode_off",
            "found:onboarding.phone.fact.developer_disk_image=onboarding.phone.value.from_xcode",
        ])
    }

    @Test("iPhone without Xcode: the developer disk image comes with it")
    func iphoneNeedsXcode() {
        let card = Self.ios([
            Self.check("pairing", .passed), Self.check("os_version", .passed),
            Self.check("developer_mode", .passed), Self.check("developer_disk_image", .blocked),
        ], xcodeMissing: true)
        #expect(card.identity == "needs_xcode" && card.button == nil && !card.waiting)
        #expect(Self.key(card.detail) == "onboarding.phone.detail.needs_xcode")
        #expect(Self.facts(card).last == "attention:onboarding.phone.fact.developer_disk_image=onboarding.phone.value.comes_with_xcode")
    }

    @Test("A missing image offers preparation for the connected iPhone")
    func iphonePrepare() {
        let card = Self.ios([
            Self.check("pairing", .passed), Self.check("os_version", .passed),
            Self.check("developer_mode", .passed), Self.check("developer_disk_image", .blocked),
        ])
        #expect(card.identity == "prepare" && !card.isReady)
        #expect(card.button?.action == .prepare(deviceID: "device-1"))
        #expect(Self.facts(card).last == "attention:onboarding.phone.fact.developer_disk_image=device.prepare.not_mounted")
    }

    @Test("An unreadable prerequisite never offers to prepare the iPhone")
    func iphonePrepareNeedsKnownDeveloperMode() {
        let card = Self.ios([
            Self.check("pairing", .passed), Self.check("os_version", .passed),
            Self.check("developer_mode", .unknown), Self.check("developer_disk_image", .blocked),
        ])
        #expect(card.button == nil && !card.isReady)
    }

    @Test("iPhone with an old iOS: the minimum comes from the daemon by interpolation, the system row shows the version")
    func iphoneOldOS() {
        let card = Self.ios([
            Self.check("pairing", .passed), Self.check("os_version", .blocked),
            Self.check("developer_mode", .passed), Self.check("developer_disk_image", .passed),
        ], runtime: "iOS 16.4", minimum: 17)
        #expect(card.identity == "old_os" && card.button == nil && !card.isReady)
        #expect(Self.key(card.detail) == "device.unavailable.os_version_unsupported.ios.title %lld")
        #expect(Self.facts(card).last == "attention:iOS 16.4=onboarding.phone.value.update_in_settings")
    }

    @Test("Old iOS without the daemon's number: the unversioned sentence, and the system row has no version")
    func iphoneOldOSUnversioned() {
        let card = Self.ios([Self.check("pairing", .passed), Self.check("os_version", .blocked)], runtime: nil)
        #expect(Self.key(card.detail) == "device.unavailable.os_version_unsupported.ios.title_unversioned")
        #expect(Self.facts(card).last == "attention:onboarding.fact.title.system.ios=onboarding.phone.value.update_in_settings")
    }

    @Test("Locked iPhone: waits for the person to unlock it, Trail never does")
    func iphoneLocked() {
        let card = Self.ios([Self.check("pairing", .unknown), Self.check("lock", .attention)])
        #expect(card.identity == "locked" && card.waiting && card.button == nil)
        #expect(Self.key(card.detail) == "onboarding.phone.detail.unlock")
        #expect(Self.facts(card).first == "blocked:onboarding.phone.fact.trust=onboarding.phone.value.checked_later")
    }

    @Test("iPhone with every check passed: ready, Continue may go on")
    func iphoneReady() {
        let card = Self.ios(Self.iosAllPassed)
        #expect(card.identity == "ready" && card.isReady && card.tone == .ready && card.symbol == "trail.success-fill")
        #expect(Self.key(card.detail) == "onboarding.phone.ready")
        #expect(Self.facts(card) == [
            "found:onboarding.phone.fact.trust=onboarding.phone.value.done",
            "found:onboarding.phone.fact.developer_mode=onboarding.phone.value.mode_on",
            "found:onboarding.phone.fact.developer_disk_image=onboarding.phone.value.from_xcode",
        ])
    }

    @Test("A device whose checks did not arrive yet is read, not ready")
    func checksNotArrived() {
        let card = Self.ios([])
        #expect(card.identity == "checking" && card.waiting && !card.isReady)
        #expect(Self.key(card.detail) == "platform_setup.checking")
    }

    // MARK: Android, one test per mock state

    @Test("Android not authorized yet: waits for Allow on the device")
    func androidUnauthorized() {
        let card = Self.android([Self.check("adb_authorization", .blocked)])
        #expect(card.identity == "unauthorized" && card.waiting && card.button == nil)
        #expect(Self.key(card.detail) == "onboarding.phone.detail.allow")
        #expect(Self.facts(card) == [
            "found:onboarding.phone.fact.usb_debugging=onboarding.phone.value.debug_on",
            "attention:onboarding.phone.fact.allow_mac=onboarding.phone.value.waiting_device",
            "blocked:onboarding.phone.fact.manufacturer_lock=onboarding.phone.value.checked_later",
        ])
    }

    private static let gateChecks = [
        check("adb_authorization", .passed), check("os_version", .passed), check("input_injection", .blocked),
    ]

    @Test("Android blocked by the manufacturer, Xiaomi family: the Install via USB step with the maker by interpolation")
    func androidManufacturerGate() {
        let card = Self.android(Self.gateChecks, manufacturer: "Xiaomi")
        #expect(card.identity == "manufacturer_gate" && !card.waiting && !card.isReady)
        #expect(Self.key(card.detail) == "onboarding.phone.detail.manufacturer_gate %@")
        #expect(card.button?.help == .manufacturerGate(maker: "Xiaomi"))
        #expect(Self.key(card.button!.title) == "onboarding.phone.how_to_allow")
        #expect(Self.facts(card) == [
            "found:onboarding.phone.fact.usb_debugging=onboarding.phone.value.debug_on",
            "found:onboarding.phone.fact.allow_mac=onboarding.phone.value.done",
            "attention:onboarding.phone.fact.manufacturer_lock=onboarding.phone.value.install_via_usb_off",
        ])
    }

    @Test("Android blocked by another brand: the general USB-control step, and a lowercase maker reads as a name")
    func androidManufacturerGateOtherBrand() {
        for maker in ["samsung", "motorola", nil] as [String?] {
            let card = Self.android(Self.gateChecks, manufacturer: maker)
            #expect(card.identity == "usb_control" && !card.waiting && !card.isReady)
            #expect(Self.key(card.detail) == "onboarding.phone.detail.usb_control")
            #expect(card.button?.help == .usbControl)
            #expect(Self.key(card.button!.title) == "onboarding.phone.how_to_allow")
            #expect(Self.facts(card).last
                == "attention:onboarding.phone.fact.manufacturer_lock=onboarding.phone.value.blocked")
        }
        #expect(Card.makerName("samsung") == "Samsung")
        #expect(Card.makerName("OnePlus") == "OnePlus")
        #expect(Card.makerName("HUAWEI") == "HUAWEI")
        #expect(Card.makerName("  ") == nil && Card.makerName(nil) == nil)
    }

    @Test("Redmi and POCO report Xiaomi: the whole family gets the Xiaomi steps; other makers and none do not")
    func xiaomiFamily() {
        #expect(Card.isXiaomiFamily("Xiaomi") && Card.isXiaomiFamily("xiaomi") && Card.isXiaomiFamily("POCO"))
        #expect(!Card.isXiaomiFamily("samsung") && !Card.isXiaomiFamily(nil) && !Card.isXiaomiFamily(""))
        let help = Card.make(.init(
            devices: [Self.device(.android, manufacturer: "Xiaomi")], probes: [Self.probe(.android, Self.gateChecks)],
            iosEntry: nil, androidEntry: nil
        )).button?.help
        #expect(help?.id == "manufacturerGate")
        #expect(Card.Help.usbControl.id == "usbControl")
    }

    @Test("Android with an old system: the minimum is the daemon's SDK level by interpolation")
    func androidOldOS() {
        let card = Self.android([
            Self.check("adb_authorization", .passed), Self.check("os_version", .blocked),
            Self.check("input_injection", .unknown),
        ], minimum: 34)
        #expect(card.identity == "old_os" && card.button == nil)
        #expect(Self.key(card.detail) == "device.unavailable.os_version_unsupported.android.title %@")
    }

    @Test("Android with every check passed: ready")
    func androidReady() {
        let card = Self.android(Self.androidReadyChecks)
        #expect(card.identity == "ready" && card.isReady)
        #expect(Self.facts(card) == [
            "found:onboarding.phone.fact.usb_debugging=onboarding.phone.value.debug_on",
            "found:onboarding.phone.fact.allow_mac=onboarding.phone.value.done",
            "found:onboarding.phone.fact.manufacturer_lock=onboarding.phone.value.none",
        ])
    }

    @Test("Android without adb and a job in flight: adb comes with the emulator download")
    func androidAdbComingWithEmulator() {
        let entry = TrailPlatformSetupEntry(
            platform: .android, status: .needsAction,
            plan: [TrailPlatformSetupStep(kind: .download, component: "platform-tools")],
            job: Self.liveJob(steps: [.download, .install, .createDevice])
        )
        let card = Self.android([], entry: entry)
        #expect(card.identity == "adb_downloading" && card.waiting && card.button == nil)
        #expect(Self.key(card.detail) == "onboarding.phone.detail.adb_with_emulator")
        #expect(Self.facts(card) == [
            "working:adb=onboarding.phone.value.with_emulator",
            "blocked:onboarding.phone.fact.usb_debugging=onboarding.phone.value.after_adb",
            "blocked:onboarding.phone.fact.allow_mac=onboarding.phone.value.after_adb",
        ])
    }

    @Test("Android without adb and an adb-only job in flight: the card says it gets adb alone")
    func androidAdbGettingAlone() {
        let entry = TrailPlatformSetupEntry(
            platform: .android, status: .needsAction,
            plan: [TrailPlatformSetupStep(kind: .download, component: "platform-tools")],
            job: Self.liveJob(steps: [.download, .install])
        )
        let card = Self.android([], entry: entry)
        #expect(card.identity == "adb_getting" && card.waiting && card.button == nil)
        #expect(Self.key(card.detail) == "onboarding.phone.detail.adb_getting")
    }

    @Test("Android without adb and nothing running: the button gets adb alone, sized by the platform-tools steps")
    func androidAdbMissing() throws {
        let entry = TrailPlatformSetupEntry(
            platform: .android, status: .needsAction,
            plan: [
                TrailPlatformSetupStep(kind: .download, downloadBytes: 7_000_000, component: "platform-tools"),
                TrailPlatformSetupStep(kind: .install, component: "platform-tools"),
                TrailPlatformSetupStep(kind: .download, downloadBytes: 300_000_000, component: "emulator"),
            ],
            licenses: [TrailPlatformSetupLicense(id: "android-sdk-license", accepted: false)]
        )
        let card = Self.android([], entry: entry)
        #expect(card.identity == "adb_missing" && !card.waiting && !card.isReady)
        let button = try #require(card.button)
        #expect(Self.key(button.title) == "onboarding.phone.action.get_adb %@")
        #expect(button.action == .getADB(licenses: ["android-sdk-license"]))
        #expect(Card.adb(entry) == .missing(bytes: 7_000_000, licenses: ["android-sdk-license"]))
        #expect(Self.key(card.detail) == "onboarding.phone.detail.adb_missing")
        #expect(Self.facts(card).first == "missing:adb=onboarding.fact.value.not_downloaded")
    }

    @Test("Android entry without platform-tools in the plan, missing or unknown: adb is there")
    func adbPresent() {
        #expect(Card.adb(nil) == .present)
        #expect(Card.adb(TrailPlatformSetupEntry(platform: .android, status: .ready)) == .present)
    }

    // MARK: Continue

    @Test("A ready device on a cable counts as a start for Continue; a device that waits does not")
    func physicalReadyStartsTheSetup() {
        let nothing = TrailPlatformSetupSnapshot(platforms: [], disk: TrailPlatformSetupDisk(freeBytes: 1, volume: "/"))
        #expect(!OnboardingPresentation.hasStarted(snapshot: nothing))
        #expect(OnboardingPresentation.hasStarted(snapshot: nothing, physicalReady: Self.ios(Self.iosAllPassed).isReady))
        #expect(!OnboardingPresentation.hasStarted(
            snapshot: nothing, physicalReady: Self.ios([Self.check("pairing", .blocked)]).isReady
        ))
    }

    @Test("xcodeMissing reads the plan's blocked toolchain over the entry's reason")
    func xcodeMissingFromPlan() {
        #expect(OnboardingPresentation.xcodeMissing(nil) == false)
        #expect(OnboardingPresentation.xcodeMissing(TrailPlatformSetupEntry(platform: .ios, status: .ready)) == false)
        #expect(OnboardingPresentation.xcodeMissing(
            TrailPlatformSetupEntry(platform: .ios, status: .needsAction, reason: .xcodeNotInstalled)
        ))
    }

    private static func liveJob(steps: [TrailPlatformSetupStepKind] = [.download]) -> TrailPlatformSetupJob {
        TrailPlatformSetupJob(
            id: "job", platform: .android, steps: steps, phase: .downloading, outcome: nil,
            startedAt: Date(), updatedAt: Date()
        )
    }
}
