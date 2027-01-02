import SwiftUI
import TrailClient

/// Info › Language & Region and Date & Time (the mock's
/// `RegionalSections` is the reference). Each section has small borderless Discard/Apply in its
/// header while something waits, and applies only itself; nothing applies on pick. The footer says
/// what applying does, read from the daemon's effect tables. Names of languages, regions and zones are data,
/// formatted by `Locale`.
struct RegionalSections: View {
    let controller: RegionalSettingsController
    let applicationName: String?
    let relaunchArguments: () -> [String]

    var body: some View {
        if let draft = controller.draft, let capabilities = controller.capabilities {
            Section {
                RegionalLanguageRows(controller: controller, draft: draft, capabilities: capabilities)
                    .disabled(controller.isApplying)
            } header: {
                header("info.regional.language_region", scope: .language)
            } footer: {
                effectFooter(.language)
            }
            Section {
                RegionalTimeRows(controller: controller, draft: draft, capabilities: capabilities)
                    .disabled(controller.isApplying)
            } header: {
                header("info.regional.date_time", scope: .time)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if draft.timeMode == .statusBar {
                        Text("info.regional.status_bar_footer")
                    }
                    if capabilities.readOnlyFields.contains(.timeZone) {
                        Text("info.regional.ios_time_zone_footer")
                    }
                    effectFooter(.time)
                }
            }
        }
    }

    private func header(_ title: LocalizedStringResource, scope: RegionalScope) -> some View {
        RegionalSectionHeader(
            title: title,
            controller: controller,
            scope: scope,
            consequence: consequence(scope),
            apply: { controller.apply(scope, relaunchArguments: relaunchArguments()) }
        )
    }

    @ViewBuilder
    private func effectFooter(_ scope: RegionalScope) -> some View {
        if controller.hasPending(scope), let consequence = consequence(scope) {
            Text(consequence)
        }
    }

    /// What applying this section does, from the effect tables.
    private func consequence(_ scope: RegionalScope) -> LocalizedStringResource? {
        guard let effect = controller.effects[scope] else { return nil }
        switch (effect.restartsHomeScreen, effect.relaunchesApplication, applicationName) {
        case (true, _, let name?): return "info.regional.effect.restart_app \(name)"
        case (true, _, nil): return "info.regional.effect.restart"
        case (false, true, let name?): return "info.regional.effect.reopen_app \(name)"
        // No app chosen: nothing of the person's reopens.
        case (false, true, nil): return "info.regional.effect.immediate"
        case (false, false, _): return "info.regional.effect.immediate"
        }
    }
}

/// Maps a scope's phase onto the shared header (the same one Toolsets uses).
private struct RegionalSectionHeader: View {
    let title: LocalizedStringResource
    let controller: RegionalSettingsController
    let scope: RegionalScope
    let consequence: LocalizedStringResource?
    let apply: () -> Void

    var body: some View {
        PendingChangeSectionHeader(
            title: title,
            phase: phase,
            hasPending: controller.hasPending(scope) && !controller.isApplying,
            discard: { controller.discard(scope) },
            apply: apply,
            applyHelp: consequence
        )
    }

    private var phase: PendingChangePhase {
        switch controller.phase(scope) {
        case .applying(let restarts):
            .applying(restarts ? "info.regional.restarting" : "info.regional.applying")
        case .applied: .applied
        case .failed: .failed
        case .idle: .idle
        }
    }
}

// MARK: - Rows

private struct RegionalLanguageRows: View {
    let controller: RegionalSettingsController
    let draft: RegionalDraft
    let capabilities: RegionalCapabilities

    var body: some View {
        Picker(selection: binding(\.language)) {
            ForEach(RegionalChoices.languages(including: draft.language, supported: capabilities.supported), id: \.self) {
                Text(verbatim: RegionalChoices.languageName($0))
            }
        } label: {
            PendingChangeRowLabel(title: "info.regional.language", pending: controller.languageChanged(\.language))
        }
        .disabled(capabilities.readOnlyFields.contains(.languages))
        // Android takes the region from the language ("English (United States)").
        if capabilities.regionIsIndependent {
            Picker(selection: binding(\.region)) {
                ForEach(RegionalChoices.regions(including: draft.region, language: draft.language, supported: capabilities.supported), id: \.self) {
                    Text(verbatim: RegionalChoices.regionName($0)).tag(Optional($0))
                }
            } label: {
                PendingChangeRowLabel(title: "info.regional.region", pending: controller.regionChanged)
            }
            .disabled(capabilities.readOnlyFields.contains(.region))
        }
    }

    private func binding<Value>(_ field: WritableKeyPath<RegionalDraft, Value>) -> Binding<Value> {
        Binding(
            get: { controller.draft?[keyPath: field] ?? draft[keyPath: field] },
            set: { controller.draft?[keyPath: field] = $0 }
        )
    }
}

private struct RegionalTimeRows: View {
    let controller: RegionalSettingsController
    let draft: RegionalDraft
    let capabilities: RegionalCapabilities

    /// The zone is shown, not chosen (a physical iOS device ignores a zone written by Trail): one disabled row
    /// holding the device's zone, like the disabled custom time below.
    private var zoneIsReadOnly: Bool { capabilities.readOnlyFields.contains(.timeZone) }

    var body: some View {
        Picker(selection: Binding(
            get: { controller.draft?.timeZone },
            set: { controller.draft?.timeZone = $0 }
        )) {
            if !zoneIsReadOnly {
                if let automaticZone {
                    Text("info.regional.time_zone_automatic \(RegionalChoices.timeZoneName(automaticZone))")
                        .tag(String?.none)
                } else {
                    Text("info.regional.time_zone_automatic_plain")
                        .tag(String?.none)
                }
                Divider()
            }
            ForEach(zoneChoices, id: \.self) {
                Text(verbatim: RegionalChoices.timeZoneName($0)).tag(Optional($0))
            }
        } label: {
            PendingChangeRowLabel(title: "info.regional.time_zone", pending: controller.timeZoneChanged)
        }
        .disabled(zoneIsReadOnly)

        Picker(selection: Binding(
            get: { controller.draft?.timeMode ?? draft.timeMode },
            set: { controller.setTimeMode($0) }
        )) {
            ForEach(capabilities.timeModes, id: \.self) { mode in
                Text(RegionalChoices.title(of: mode, platform: capabilities.platform)).tag(mode)
            }
        } label: {
            PendingChangeRowLabel(title: "info.regional.time", pending: controller.timeChanged)
        }
        // One mode is shown, not chosen (a physical iOS device keeps the network's time).
        .disabled(capabilities.timeModes.count < 2)

        // Always the same control (disabled on automatic, showing now): the row keeps its height.
        // The time is the device's (D7): the picker reads and writes it in the device's zone.
        Group {
            if draft.timeMode.usesCustomTime {
                // Follows the device's moving time until the person picks a date.
                RegionalMovingDatePicker(controller: controller)
            } else {
                DatePicker("info.regional.custom_time", selection: .constant(Date.now))
                    .disabled(true)
            }
        }
        .environment(
            \.timeZone,
            TimeZone(identifier: draft.timeZone ?? automaticZone ?? controller.applied?.effectiveTimeZone ?? "") ?? .current
        )
    }

    private var zoneChoices: [String] {
        if zoneIsReadOnly { return draft.timeZone.map { [$0] } ?? [] }
        return RegionalChoices.timeZones(including: draft.timeZone, supported: capabilities.supported)
    }

    /// The zone "automatic" resolves to: the Mac's on iOS. On Android it is the network's zone,
    /// known only while the device is on automatic; otherwise nil (the label names no zone).
    private var automaticZone: String? {
        switch capabilities.platform {
        case .iOSSimulator:
            TimeZone.current.identifier
        case .iOSDevice:
            // The device's zone is read only: it is shown as it is, with no "automatic" choice.
            nil
        case .androidEmulator, .androidDevice, .iOSInstance, .androidInstance:
            controller.applied.flatMap { $0.timeZone == .automatic ? $0.effectiveTimeZone : nil }
        }
    }
}

/// The custom time's picker, redrawn at each minute of the time it shows. A clock of its own, not
/// a read: `TimelineView` is held back while the window is behind and its minutes are the Mac's,
/// while a custom time's minute turns at its own seconds.
private struct RegionalMovingDatePicker: View {
    let controller: RegionalSettingsController
    @State private var tick = Date.now

    var body: some View {
        DatePicker("info.regional.custom_time", selection: Binding(
            get: { _ = tick; return controller.displayedDate(at: .now) },
            set: { controller.pickDate($0) }
        ))
        .task {
            while !Task.isCancelled {
                let shown = controller.displayedDate(at: .now).timeIntervalSinceReferenceDate
                let toNextMinute = 60 - shown.truncatingRemainder(dividingBy: 60) + 0.05
                do {
                    try await Task.sleep(for: .seconds(toNextMinute))
                } catch {
                    // Task.sleep throws only when the view leaves: the clock stops with it.
                    return
                }
                tick = .now
            }
        }
    }
}

// MARK: - Choices (data, formatted by Locale)

enum RegionalChoices {
    /// Languages the iOS Simulator and the Android Emulator ship, BCP 47.
    private static let knownLanguages = [
        "en-US", "en-GB", "en-AU", "pt-BR", "pt-PT", "es-ES", "es-MX", "fr-FR", "fr-CA", "de-DE", "it-IT",
        "nl-NL", "ja-JP", "ko-KR", "zh-Hans", "zh-Hant", "ru-RU", "ar-SA", "he-IL", "hi-IN", "tr-TR",
        "pl-PL", "sv-SE", "da-DK", "nb-NO", "fi-FI", "cs-CZ", "el-GR", "hu-HU", "ro-RO", "uk-UA",
        "th-TH", "vi-VN", "id-ID", "ms-MY", "ca-ES", "hr-HR", "sk-SK",
    ]

    /// What the device lists, or (when it does not say) a common set. The current value is always offered.
    static func languages(including current: String, supported: RegionalSupport?) -> [String] {
        let base = supported?.languages ?? knownLanguages
        let list = base.contains(current) ? base : [current] + base
        return list.sorted { languageName($0).localizedStandardCompare(languageName($1)) == .orderedAscending }
    }

    /// The regions the device lists, for the language when it lists them per language; otherwise every region.
    static func regions(including current: String?, language: String, supported: RegionalSupport?) -> [String] {
        var codes: [String]
        let key = languageKey(language)
        // A device may key a language without its script (`zh` for `zh-Hans`): the bare code before every region.
        let bare = Locale.Language.Components(identifier: language).languageCode?.identifier
        let perLanguage = supported?.languageRegions
        let paired = perLanguage?.first(where: { $0.language == key }) ?? perLanguage?.first(where: { $0.language == bare })
        if let listed = paired?.regions ?? supported?.regions {
            codes = listed
        } else {
            codes = Locale.Region.isoRegions
                .filter { $0.subRegions.isEmpty }
                .map(\.identifier)
                .filter { $0.count == 2 && Locale.current.localizedString(forRegionCode: $0) != nil }
        }
        if let current, !codes.contains(current) { codes.append(current) }
        return codes.sorted { regionName($0).localizedStandardCompare(regionName($1)) == .orderedAscending }
    }

    static func timeZones(including current: String?, supported: RegionalSupport?) -> [String] {
        var zones = supported?.timeZones ?? TimeZone.knownTimeZoneIdentifiers
        if let current, !zones.contains(current) { zones.append(current) }
        return zones.sorted()
    }

    /// The language with its script, as the device keys its regions (`pt-BR` → `pt`, `zh-Hans-CN` → `zh-Hans`).
    static func languageKey(_ language: String) -> String {
        let components = Locale.Language.Components(identifier: language)
        guard let code = components.languageCode?.identifier else { return language }
        guard let script = components.script?.identifier else { return code }
        return "\(code)-\(script)"
    }

    static func languageName(_ identifier: String) -> String {
        Locale.current.localizedString(forIdentifier: identifier) ?? identifier
    }

    static func regionName(_ code: String) -> String {
        Locale.current.localizedString(forRegionCode: code) ?? code
    }

    /// Formatted once per zone: the menu lists every known zone.
    @MainActor private static var timeZoneNames: [String: String] = [:]

    /// "São Paulo · GMT-3": the ICU's city of the zone and its offset.
    @MainActor static func timeZoneName(_ identifier: String) -> String {
        if let cached = timeZoneNames[identifier] { return cached }
        let name = formattedTimeZoneName(identifier)
        timeZoneNames[identifier] = name
        return name
    }

    private static func formattedTimeZoneName(_ identifier: String) -> String {
        guard let zone = TimeZone(identifier: identifier) else { return identifier }
        // VVV: the zone's exemplar city, in the Mac's language ("São Paulo", "Tóquio").
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.timeZone = zone
        formatter.dateFormat = "VVV"
        let city = formatter.string(from: .now)
        let offset = zone.localizedName(for: .shortStandard, locale: .current) ?? ""
        return offset.isEmpty ? city : "\(city) · \(offset)"
    }

    static func title(of mode: RegionalTimeMode, platform: RegionalPlatform) -> LocalizedStringResource {
        switch mode {
        case .automatic:
            platform != .iOSSimulator ? "info.regional.mode.automatic" : "info.regional.mode.mac"
        case .statusBar: "info.regional.mode.status_bar"
        case .application: "info.regional.mode.application"
        case .manual: "info.regional.mode.manual"
        }
    }
}
