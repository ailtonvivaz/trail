import SwiftUI
import TrailClient
import TrailMirror

/// One thing a platform needs on this Mac and how Trail found it (the `.card` density of the setup
/// row): the tool, the system version, the device that comes out of the setup. Titles and values
/// are localized pieces or data (a version, a device name, a path), never loose strings.
struct PlatformSetupFact: Equatable, Identifiable {
    /// The icon says who acts: `missing` = Trail gets or creates it (open circle); `attention` = the
    /// person acts outside Trail (install Xcode); `blocked` = waits for the step before; `working` =
    /// Trail is on it; `found` = ready.
    enum Status: Equatable { case found, missing, attention, working, blocked }

    /// A piece of text: a catalog key, or data that is shown as it is.
    enum Content: Equatable {
        case localized(LocalizedStringResource)
        case verbatim(String)
        /// A file path: opens in Finder, as everywhere in the Desktop.
        case path(String)
    }

    var status: Status
    var title: Content
    var value: Content

    /// The title names the fact for the grid's identity (stable while the value changes).
    var id: String {
        switch title {
        case let .localized(resource): resource.key
        case let .verbatim(string), let .path(string): string
        }
    }

    var symbol: String {
        switch status {
        case .found: "trail.success-fill"
        case .missing: "circle"
        case .attention: "trail.alert-fill"
        case .working: "arrow.down.circle.fill"
        case .blocked: "minus.circle"
        }
    }

    var tint: Color {
        switch status {
        case .found: .green
        case .missing, .blocked: .secondary
        case .attention: .orange
        case .working: .accentColor
        }
    }
}

/// The facts as a grid under a card's header: status icon, title, value. One column start for the values
/// across the cards of a page. Shared by the platform cards and the physical device's card.
struct PlatformSetupFactsGrid: View {
    let facts: [PlatformSetupFact]

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 4) {
            ForEach(facts) { fact in
                GridRow {
                    Image(symbol: fact.symbol).foregroundStyle(fact.tint)
                        .accessibilityHidden(true)
                    factText(fact.title).frame(minWidth: 128, alignment: .leading)
                    Group {
                        if case let .path(path) = fact.value {
                            RevealablePathView(path: path, font: .subheadline)
                        } else {
                            factText(fact.value).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.leading, 6)
                }
            }
        }
        .font(.subheadline)
    }

    @ViewBuilder
    private func factText(_ content: PlatformSetupFact.Content) -> some View {
        switch content {
        case let .localized(resource): Text(resource)
        case let .verbatim(string), let .path(string): Text(verbatim: string)
        }
    }
}

/// What Trail found on this Mac for a platform, from the daemon's `PlatformSetupEntry` alone: the
/// codes become `onboarding.fact.*` keys (en first). A pure function, so the tests cover every
/// reason and job phase without a window.
enum PlatformSetupFacts {
    static func make(entry: TrailPlatformSetupEntry) -> [PlatformSetupFact] {
        switch entry.platform {
        case .ios: iOS(entry)
        case .android: android(entry)
        }
    }

    // MARK: iOS

    private static func iOS(_ entry: TrailPlatformSetupEntry) -> [PlatformSetupFact] {
        let system = systemTitle(entry, fallback: "onboarding.fact.title.system.ios")
        let device = deviceTitle(entry, fallback: "onboarding.fact.title.simulator")
        let live = liveJob(entry)
        if entry.status == .unsupported { return [] }
        if entry.status == .checking, entry.toolchain == nil {
            return [checking(.verbatim("Xcode")), checking(system), checking(device)]
        }
        func blocked(_ xcode: PlatformSetupFact) -> [PlatformSetupFact] {
            [xcode,
             .init(status: .blocked, title: system, value: .localized("onboarding.fact.value.after_xcode")),
             .init(status: .blocked, title: device, value: .localized("onboarding.fact.value.after_xcode"))]
        }
        let toolchainTitle = entry.toolchain.map { PlatformSetupFact.Content.verbatim("\($0.name) \($0.version)") } ?? .verbatim("Xcode")
        switch effectiveReason(entry) {
        case .xcodeNotInstalled:
            return blocked(.init(
                status: .attention, title: .verbatim("Xcode"),
                value: .localized("onboarding.fact.value.get_from_app_store")
            ))
        case .xcodeUnsupported:
            let value: PlatformSetupFact.Content = if let minimum = entry.toolchain?.minimumVersion {
                .localized("onboarding.fact.value.needs_version \(minimum)")
            } else {
                .localized("onboarding.fact.value.needs_newer")
            }
            return blocked(.init(status: .attention, title: toolchainTitle, value: value))
        case .xcodeNeedsFirstLaunch:
            return blocked(.init(
                status: .attention, title: toolchainTitle, value: .localized("onboarding.fact.value.open_once")
            ))
        default:
            break
        }
        let xcode = PlatformSetupFact(status: .found, title: toolchainTitle, value: xcodeValue(entry))
        return [xcode, iOSSystem(entry, title: system, live: live), deviceFact(entry, title: device, live: live)]
    }

    private static func xcodeValue(_ entry: TrailPlatformSetupEntry) -> PlatformSetupFact.Content {
        // The developer directory sits inside Xcode.app: the app is what the person knows.
        guard let path = entry.toolchain?.path else { return .localized("onboarding.fact.value.installed") }
        if let range = path.range(of: ".app") { return .path(String(path[..<range.upperBound])) }
        return .path(path)
    }

    private static func iOSSystem(
        _ entry: TrailPlatformSetupEntry, title: PlatformSetupFact.Content, live: TrailPlatformSetupPhase?
    ) -> PlatformSetupFact {
        if entry.system?.installed == true {
            return .init(status: .found, title: title, value: .localized("onboarding.fact.value.installed"))
        }
        if let live, let value = transferValue(live) {
            return .init(status: .working, title: title, value: value)
        }
        return .init(status: .missing, title: title, value: .localized("onboarding.fact.value.not_downloaded"))
    }

    // MARK: Android

    private static func android(_ entry: TrailPlatformSetupEntry) -> [PlatformSetupFact] {
        let system = systemTitle(entry, fallback: "onboarding.fact.title.system.android")
        let device = deviceTitle(entry, fallback: "onboarding.fact.title.emulator")
        let live = liveJob(entry)
        if entry.status == .unsupported { return [] }
        if entry.status == .checking, entry.plan.isEmpty {
            return [checking(.verbatim("adb")), checking(system), checking(device)]
        }
        let needsTools = entry.plan.contains { $0.component == "platform-tools" }
        let needsEmulator = entry.plan.contains { $0.component == "emulator" }
        let needsImage = entry.plan.contains { $0.component?.hasPrefix("system-images") == true }
        let transfer = live.flatMap(transferValue)

        // adb first: it is all a real phone needs, and the emulator's first piece. Its path is the adb
        // in use (Homebrew's, the SDK's) as the daemon's `components` say; "Installed" when it gives none.
        let adbPath = entry.components.first { $0.id == "platform-tools" }?.path
        let adb = pieceFact(
            title: .verbatim("adb"), missing: needsTools, transfer: transfer,
            foundValue: adbPath.map { .path($0) } ?? .localized("onboarding.fact.value.installed")
        )

        let pieceTitle: PlatformSetupFact.Content
        var missingValue: PlatformSetupFact.Content = .localized("onboarding.fact.value.not_downloaded")
        switch (needsEmulator, needsImage) {
        case (true, true):
            pieceTitle = .localized("onboarding.fact.title.emulator_and_system \(systemName(entry))")
        case (true, false):
            pieceTitle = .localized("onboarding.fact.title.emulator")
            if entry.reason == .toolsOutdated {
                missingValue = .localized("onboarding.fact.value.update_for \(systemName(entry))")
            }
        case (false, true):
            pieceTitle = system
        case (false, false):
            pieceTitle = entry.system == nil
                ? .localized("onboarding.fact.title.emulator")
                : .localized("onboarding.fact.title.emulator_and_system \(systemName(entry))")
        }
        let piece = pieceFact(
            title: pieceTitle, missing: needsEmulator || needsImage, transfer: transfer, missingValue: missingValue
        )
        return [adb, piece, deviceFact(entry, title: device, live: live)]
    }

    private static func pieceFact(
        title: PlatformSetupFact.Content,
        missing: Bool,
        transfer: PlatformSetupFact.Content?,
        missingValue: PlatformSetupFact.Content = .localized("onboarding.fact.value.not_downloaded"),
        foundValue: PlatformSetupFact.Content = .localized("onboarding.fact.value.installed")
    ) -> PlatformSetupFact {
        guard missing else {
            return .init(status: .found, title: title, value: foundValue)
        }
        if let transfer { return .init(status: .working, title: title, value: transfer) }
        return .init(status: .missing, title: title, value: missingValue)
    }

    // MARK: Shared

    private static func deviceFact(
        _ entry: TrailPlatformSetupEntry, title: PlatformSetupFact.Content, live: TrailPlatformSetupPhase?
    ) -> PlatformSetupFact {
        if entry.device?.exists == true {
            return .init(status: .found, title: title, value: .localized("onboarding.fact.value.ready"))
        }
        if live == .creating {
            return .init(status: .working, title: title, value: .localized("onboarding.fact.value.creating"))
        }
        // The device is made last: "Not created" once what it runs on is there, "Created last" before.
        let systemThere = entry.reason == .deviceMissing
        return .init(
            status: .missing, title: title,
            value: .localized(systemThere ? "onboarding.fact.value.not_created" : "onboarding.fact.value.created_last")
        )
    }

    /// The phase of the platform's running job (outcome not decided yet); nil when none runs.
    private static func liveJob(_ entry: TrailPlatformSetupEntry) -> TrailPlatformSetupPhase? {
        guard let job = entry.job, job.outcome == nil else { return nil }
        return job.phase
    }

    /// "Downloading" / "Installing" for the phases that move packages; nil for the others.
    private static func transferValue(_ phase: TrailPlatformSetupPhase) -> PlatformSetupFact.Content? {
        switch phase {
        case .preparing, .downloading, .waitingNetwork, .stalled: .localized("onboarding.fact.value.downloading")
        case .installing: .localized("onboarding.fact.value.installing")
        case .creating, .cancelling: nil
        }
    }

    /// The reason the platform waits on, the plan's own blocked toolchain winning (as the row does).
    private static func effectiveReason(_ entry: TrailPlatformSetupEntry) -> TrailPlatformSetupReason? {
        for step in entry.plan {
            if case let .toolchain(reason)? = step.blockedBy { return reason }
        }
        return entry.reason
    }

    private static func systemName(_ entry: TrailPlatformSetupEntry) -> String {
        entry.system.map { "\($0.name) \($0.version)" } ?? "Android"
    }

    private static func systemTitle(_ entry: TrailPlatformSetupEntry, fallback: LocalizedStringResource) -> PlatformSetupFact.Content {
        entry.system.map { .verbatim("\($0.name) \($0.version)") } ?? .localized(fallback)
    }

    private static func deviceTitle(_ entry: TrailPlatformSetupEntry, fallback: LocalizedStringResource) -> PlatformSetupFact.Content {
        entry.device.map { .verbatim($0.name) } ?? .localized(fallback)
    }

    private static func checking(_ title: PlatformSetupFact.Content) -> PlatformSetupFact {
        .init(status: .missing, title: title, value: .localized("platform_setup.checking"))
    }
}
