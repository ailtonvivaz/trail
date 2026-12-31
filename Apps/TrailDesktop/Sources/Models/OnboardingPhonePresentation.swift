import Foundation
import TrailClient
import TrailMirror

/// The "Physical Device" card of the onboarding's This Mac page: a real device on a cable, with its
/// own checklist like a simulator has. A pure value over the pushed state (devices, the Doctor's
/// per-device checks, the platform setup entries), so the tests cover every state without a window.
///
/// Trail never turns anything on for the person: pairing, Developer Mode, USB debugging and the
/// manufacturer's setting are theirs. The card shows what is missing and, with a button, how.
struct OnboardingPhoneCard: Equatable {
    enum Tone: Equatable {
        /// Nothing to do yet (no device, or the step before this one).
        case secondary
        /// The person acts on the device, or the Mac needs something first.
        case attention
        case ready
    }

    enum Title: Equatable {
        /// No device on a cable.
        case generic
        /// The device's own name (data).
        case device(String)
    }

    /// The sheet a button opens: a numbered path of steps, what Trail does meanwhile, one common snag.
    enum Help: Identifiable, Equatable {
        case developerMode
        case usbDebugging
        /// Xiaomi, Redmi and POCO: "Install via USB" and USB debugging (Security settings). Carries the
        /// maker's name as the device reports it, for the text.
        case manufacturerGate(maker: String)
        /// Any other brand, or one the device does not name: the general way to let a computer control
        /// the device over USB from the manufacturer's Developer options.
        case usbControl

        var id: String {
            switch self {
            case .developerMode: "developerMode"
            case .usbDebugging: "usbDebugging"
            case .manufacturerGate: "manufacturerGate"
            case .usbControl: "usbControl"
            }
        }
    }

    /// The maker as the daemon reports it, ready for a sentence: Android spells some in lowercase
    /// (`samsung`, `motorola`), which reads as a typo at the start of a line. Nil when none is known.
    static func makerName(_ manufacturer: String?) -> String? {
        guard let name = manufacturer?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return nil
        }
        return name == name.lowercased() ? name.prefix(1).uppercased() + name.dropFirst() : name
    }

    /// Whether the maker is the Xiaomi family. Redmi and POCO phones report `Xiaomi` as the
    /// manufacturer; the other two spellings cover a device that names its sub-brand.
    static func isXiaomiFamily(_ manufacturer: String?) -> Bool {
        guard let name = manufacturer?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return false
        }
        return ["xiaomi", "redmi", "poco"].contains(name)
    }

    /// A button opens help, prepares an iPhone or starts the adb setup job (`licenses` are the
    /// pending ids to show before it, empty when none).
    enum Action: Equatable {
        case help(Help)
        case prepare(deviceID: String)
        case getADB(licenses: [String])
    }

    struct Button: Equatable {
        var title: LocalizedStringResource
        var action: Action

        init(title: LocalizedStringResource, help: Help) {
            self.title = title
            self.action = .help(help)
        }

        init(title: LocalizedStringResource, action: Action) {
            self.title = title
            self.action = action
        }

        /// Only a help button opens a sheet.
        var help: Help? {
            if case let .help(help) = action { help } else { nil }
        }
    }

    /// Names the state, so a change animates without comparing text.
    var identity: String
    var title: Title
    var symbol: String
    var tone: Tone
    var detail: LocalizedStringResource
    /// Trail waits on the device (an indeterminate bar): the person acts there, or a read is on its way.
    var waiting = false
    var button: Button?
    var facts: [PlatformSetupFact] = []
    /// The device is usable as it stands: Continue may go on.
    var isReady = false
    /// The device the card is about, set only when it is ready: the one the hand-off may open. The card
    /// is the verdict (the Doctor's checks); the session's own readiness (`notProbed` until something
    /// opens it) is not asked.
    var readyDeviceID: String?

    /// adb on this Mac: an Android device needs it, and the emulator's download brings it too.
    enum ADB: Equatable {
        case present
        /// A job runs that also creates a device: adb comes with the emulator download.
        case downloading
        /// A job runs that installs adb alone (`platform-tools`, no device step).
        case gettingAlone
        /// Nothing runs: the button starts adb alone; `bytes` is that plan's download, `licenses` the
        /// pending ids the person sees first.
        case missing(bytes: Int64?, licenses: [String])
    }

    /// What the app already knows: nothing is read here, nothing polls.
    struct Input {
        var devices: [DesktopDevice]
        var probes: [DesktopHostReadinessProbe]
        var iosEntry: TrailPlatformSetupEntry?
        var androidEntry: TrailPlatformSetupEntry?
    }

    static func make(_ input: Input) -> OnboardingPhoneCard {
        guard let device = input.devices.first(where: { $0.isPhysical && $0.presence == .connected }) else {
            return generic
        }
        let readiness = input.probes.filter(\.isPhysical).flatMap(\.physicalDevices)
            .first { $0.deviceID == device.id }
        let checks = readiness ?? DesktopPhysicalDeviceReadiness(deviceID: device.id, name: device.name, checks: [])
        if device.platform == .android {
            return Android(device: device, checks: checks, adb: adb(input.androidEntry)).card
        }
        let xcodeMissing = OnboardingPresentation.xcodeMissing(input.iosEntry)
        return IOS(device: device, checks: checks, xcodeMissing: xcodeMissing).card
    }

    /// The Android entry says whether `platform-tools` (adb) is still to come.
    static func adb(_ entry: TrailPlatformSetupEntry?) -> ADB {
        guard let entry, entry.plan.contains(where: { $0.component == "platform-tools" }) else { return .present }
        if let job = entry.job, job.outcome == nil {
            return job.steps.contains(.createDevice) ? .downloading : .gettingAlone
        }
        // The adb-only plan is the entry's platform-tools steps: one size for the button, the CLI and the MCP.
        let bytes = entry.plan.filter { $0.component == "platform-tools" }.compactMap(\.downloadBytes).reduce(0, +)
        return .missing(bytes: bytes > 0 ? bytes : nil, licenses: entry.licenses.filter { !$0.accepted }.map(\.id))
    }

    // MARK: No device

    /// A phone with USB debugging off is invisible to adb, so "no device" can hide one (D6): the button
    /// opens the way to turn it on.
    private static let generic = OnboardingPhoneCard(
        identity: "none", title: .generic, symbol: "trail.usb", tone: .secondary,
        detail: "onboarding.phone.detail_none",
        button: .init(title: "onboarding.phone.no_device", help: .usbDebugging)
    )
}

// MARK: - Shared pieces

private typealias Fact = PlatformSetupFact

private extension DesktopPhysicalDeviceReadiness {
    /// The check did not pass and says so (a `.unknown` read is not a verdict).
    func needsAction(_ code: String) -> Bool {
        let status = status(of: code)
        return status == .blocked || status == .attention
    }
}

private func waiting(
    _ identity: String, _ device: DesktopDevice, _ detail: LocalizedStringResource, _ facts: [Fact]
) -> OnboardingPhoneCard {
    OnboardingPhoneCard(
        identity: identity, title: .device(device.name), symbol: "trail.alert-fill", tone: .attention,
        detail: detail, waiting: true, facts: facts
    )
}

private func step(
    _ identity: String, _ device: DesktopDevice, _ detail: LocalizedStringResource,
    button: OnboardingPhoneCard.Button? = nil, _ facts: [Fact]
) -> OnboardingPhoneCard {
    OnboardingPhoneCard(
        identity: identity, title: .device(device.name), symbol: "trail.alert-fill", tone: .attention,
        detail: detail, button: button, facts: facts
    )
}

private func checking(_ device: DesktopDevice, _ facts: [Fact]) -> OnboardingPhoneCard {
    waiting("checking", device, "platform_setup.checking", facts)
}

private func ready(_ device: DesktopDevice, _ facts: [Fact]) -> OnboardingPhoneCard {
    OnboardingPhoneCard(
        identity: "ready", title: .device(device.name), symbol: "trail.success-fill", tone: .ready,
        detail: "onboarding.phone.ready", facts: facts, isReady: true, readyDeviceID: device.id
    )
}

private func fact(_ status: Fact.Status, _ title: LocalizedStringResource, _ value: LocalizedStringResource) -> Fact {
    Fact(status: status, title: .localized(title), value: .localized(value))
}

/// The row of a check that has no verdict yet: it waits for another, or it is read later.
private func later(_ title: LocalizedStringResource, after: LocalizedStringResource? = nil) -> Fact {
    fact(.blocked, title, after ?? "onboarding.phone.value.checked_later")
}

// MARK: - iPhone

private struct IOS {
    let device: DesktopDevice
    let checks: DesktopPhysicalDeviceReadiness
    let xcodeMissing: Bool

    private var untrusted: Bool { checks.status(of: "pairing") == .blocked }
    private static let trust: LocalizedStringResource = "onboarding.phone.fact.trust"
    private static let mode: LocalizedStringResource = "onboarding.phone.fact.developer_mode"
    private static let image: LocalizedStringResource = "onboarding.phone.fact.developer_disk_image"

    var card: OnboardingPhoneCard {
        if untrusted {
            return waiting("untrusted", device, "onboarding.phone.detail.trust", facts())
        }
        if checks.needsAction("lock") {
            return waiting("locked", device, "onboarding.phone.detail.unlock", facts())
        }
        if checks.needsAction("developer_mode") {
            return step(
                "developer_mode", device, "onboarding.phone.detail.developer_mode",
                button: .init(title: "onboarding.phone.how_to_turn_on", help: .developerMode), facts()
            )
        }
        let imageMissing = checks.needsAction("developer_disk_image")
        if imageMissing, xcodeMissing {
            return step("needs_xcode", device, "onboarding.phone.detail.needs_xcode", facts())
        }
        if checks.needsAction("os_version") {
            return step("old_os", device, oldOSDetail, facts(system: oldOSFact))
        }
        if imageMissing {
            guard checks.needsDeveloperImage else { return checking(device, facts()) }
            return step(
                "prepare", device, "device.prepare.detail",
                button: .init(title: "device.prepare.action", action: .prepare(deviceID: device.id)), facts()
            )
        }
        if checks.status(of: "pairing") != .passed {
            return checking(device, facts())
        }
        return ready(device, facts())
    }

    // MARK: Pieces

    private func facts(system: Fact? = nil) -> [Fact] {
        [trustFact, modeFact, system ?? imageFact]
    }

    private var trustFact: Fact {
        switch checks.status(of: "pairing") {
        case .passed?: fact(.found, Self.trust, "onboarding.phone.value.done")
        case .blocked?: fact(.attention, Self.trust, "onboarding.phone.value.waiting_device")
        default: later(Self.trust)
        }
    }

    private var modeFact: Fact {
        switch checks.status(of: "developer_mode") {
        case .passed?: fact(.found, Self.mode, "onboarding.phone.value.mode_on")
        case .blocked?, .attention?: fact(.attention, Self.mode, "onboarding.phone.value.mode_off")
        default: later(Self.mode, after: untrusted ? "onboarding.phone.value.after_trust" : nil)
        }
    }

    private var imageFact: Fact {
        if checks.status(of: "developer_disk_image") == .passed {
            return fact(.found, Self.image, "onboarding.phone.value.from_xcode")
        }
        if xcodeMissing { return fact(.attention, Self.image, "onboarding.phone.value.comes_with_xcode") }
        if checks.needsAction("developer_disk_image") {
            return fact(.attention, Self.image, "device.prepare.not_mounted")
        }
        return later(Self.image, after: untrusted ? "onboarding.phone.value.after_trust" : nil)
    }

    /// "iOS 17 or later is required": the daemon's own number, never written in the text.
    private var oldOSDetail: LocalizedStringResource {
        PhysicalDeviceGuidance(
            code: "os_version_unsupported", isAndroid: false, minimumVersion: device.diagnosticMinimumVersion
        )?.title ?? "device.unavailable.os_version_unsupported.ios.title_unversioned"
    }

    private var oldOSFact: Fact {
        let title: Fact.Content = device.runtimeDisplayName.map { .verbatim($0) }
            ?? .localized("onboarding.fact.title.system.ios")
        return Fact(status: .attention, title: title, value: .localized("onboarding.phone.value.update_in_settings"))
    }
}

// MARK: - Android

private struct Android {
    let device: DesktopDevice
    let checks: DesktopPhysicalDeviceReadiness
    let adb: OnboardingPhoneCard.ADB

    private static let debugging: LocalizedStringResource = "onboarding.phone.fact.usb_debugging"
    private static let allow: LocalizedStringResource = "onboarding.phone.fact.allow_mac"
    private static let gate: LocalizedStringResource = "onboarding.phone.fact.manufacturer_lock"

    private var isXiaomi: Bool { OnboardingPhoneCard.isXiaomiFamily(device.manufacturer) }

    var card: OnboardingPhoneCard {
        if adb != .present { return withoutADB }
        if checks.needsAction("adb_authorization") {
            return waiting("unauthorized", device, "onboarding.phone.detail.allow", facts())
        }
        if checks.needsAction("os_version") {
            return step("old_os", device, oldOSDetail, facts())
        }
        if checks.needsAction("input_injection") {
            // The gate is the same signal for every brand; only the Xiaomi family has the known steps.
            if isXiaomi, let maker = OnboardingPhoneCard.makerName(device.manufacturer) {
                return step(
                    "manufacturer_gate", device, "onboarding.phone.detail.manufacturer_gate \(maker)",
                    button: .init(title: "onboarding.phone.how_to_allow", help: .manufacturerGate(maker: maker)),
                    facts()
                )
            }
            return step(
                "usb_control", device, "onboarding.phone.detail.usb_control",
                button: .init(title: "onboarding.phone.how_to_allow", help: .usbControl), facts()
            )
        }
        if checks.status(of: "adb_authorization") != .passed {
            return checking(device, facts())
        }
        return ready(device, facts())
    }

    // MARK: Without adb

    /// adb is all a real Android needs on this Mac. The button starts adb alone (`platform-tools`: no
    /// emulator, system image or device); a job that also creates a device brings adb with it.
    private var withoutADB: OnboardingPhoneCard {
        let adbTitle: Fact.Content = .verbatim("adb")
        let blocked = [
            later(Self.debugging, after: "onboarding.phone.value.after_adb"),
            later(Self.allow, after: "onboarding.phone.value.after_adb"),
        ]
        switch adb {
        case .present:
            return waiting("checking", device, "platform_setup.checking", blocked)
        case .downloading:
            return waiting(
                "adb_downloading", device, "onboarding.phone.detail.adb_with_emulator",
                [Fact(status: .working, title: adbTitle, value: .localized("onboarding.phone.value.with_emulator"))]
                    + blocked
            )
        case .gettingAlone:
            return waiting(
                "adb_getting", device, "onboarding.phone.detail.adb_getting",
                [Fact(status: .working, title: adbTitle, value: .localized("onboarding.phone.value.getting"))]
                    + blocked
            )
        case let .missing(bytes, licenses):
            let title: LocalizedStringResource = if let bytes {
                "onboarding.phone.action.get_adb \(bytes.formatted(.byteCount(style: .file)))"
            } else {
                "onboarding.phone.action.get_adb_no_size"
            }
            return OnboardingPhoneCard(
                identity: "adb_missing", title: .device(device.name), symbol: "circle", tone: .secondary,
                detail: "onboarding.phone.detail.adb_missing",
                button: .init(title: title, action: .getADB(licenses: licenses)),
                facts: [Fact(status: .missing, title: adbTitle, value: .localized("onboarding.fact.value.not_downloaded"))]
                    + blocked
            )
        }
    }

    // MARK: Pieces

    /// USB debugging is on whenever adb lists the device.
    private func facts() -> [Fact] {
        [fact(.found, Self.debugging, "onboarding.phone.value.debug_on"), allowFact, gateFact]
    }

    private var allowFact: Fact {
        switch checks.status(of: "adb_authorization") {
        case .passed?: fact(.found, Self.allow, "onboarding.phone.value.done")
        case .blocked?, .attention?: fact(.attention, Self.allow, "onboarding.phone.value.waiting_device")
        default: later(Self.allow)
        }
    }

    private var gateFact: Fact {
        guard checks.status(of: "adb_authorization") == .passed else { return later(Self.gate) }
        switch checks.status(of: "input_injection") {
        case .passed?: return fact(.found, Self.gate, "onboarding.phone.value.none")
        case .blocked?, .attention?:
            return fact(
                .attention, Self.gate,
                isXiaomi ? "onboarding.phone.value.install_via_usb_off" : "onboarding.phone.value.blocked")
        default: return later(Self.gate)
        }
    }

    /// "Android 14 or later is required": the daemon's own SDK level, never written in the text.
    private var oldOSDetail: LocalizedStringResource {
        PhysicalDeviceGuidance(
            code: "os_version_unsupported", isAndroid: true, minimumVersion: device.diagnosticMinimumVersion
        )?.title ?? "device.unavailable.os_version_unsupported.android.title_unversioned"
    }
}

// MARK: - From the app's state

extension DesktopAppState {
    /// The card as the pushed state says it now (devices, Doctor checks, platform setup).
    var onboardingPhone: OnboardingPhoneCard {
        .make(.init(
            devices: devices,
            probes: operability.snapshot?.hostReadiness.probes ?? [],
            iosEntry: platformSetup.entry(for: .ios),
            androidEntry: platformSetup.entry(for: .android)
        ))
    }
}
