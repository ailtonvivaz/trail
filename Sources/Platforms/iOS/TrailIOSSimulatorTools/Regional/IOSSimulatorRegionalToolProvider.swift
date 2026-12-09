import Foundation
import TrailIOSSimulator
import TrailLogging
import TrailRuntime
import TrailTools

/// Language, region and time zone of an iOS Simulator.
///
/// Language and region are the device's global preferences (`AppleLanguages`, `AppleLocale`),
/// read and written through `defaults` inside the guest so its `cfprefsd` sees every change (a
/// plist written from the host is overwritten by the daemon's cache). The time zone is the `TZ`
/// of the guest's `launchd_sim`. Apps and SpringBoard read all three when they start, so a change
/// restarts SpringBoard; the toolbox then reopens the app under test.
///
/// The clock is the Mac's. A custom time is drawn on the status bar only (`statusBarClock`), in
/// the device's zone, kept moving while a Session is open.
extension IOSSimulatorToolsProvider: RegionalToolProvider {
    private static let regionalLogger = TrailLogger(.ios, "regional")

    var regionalEnvironment: IOSSimulatorRegionalEnvironment {
        IOSSimulatorRegionalEnvironment(configuration: configuration, commandExecutor: commandExecutor)
    }

    public func regionalSettings(for context: ToolSessionContext) async throws -> RegionalSettings {
        let udid = context.deviceID.nativeIdentifier
        async let preferences = globalPreferences(udid: udid)
        async let zone = regionalEnvironment.timeZone(udid: udid)
        let (languages, region) = Self.languagesAndRegion(from: try await preferences)
        let timeZone = try await zone
        // The Simulator takes any region with any language; the three lists are the runtime's own.
        let offered = await regionalEnvironment.supportedLists(udid: udid)
        let shownTime = await statusBarClock.shownTime(deviceID: context.deviceID)
        let clock = try shownTime.map { try RegionalClock(mode: .statusBar, customTime: $0) } ?? .automatic
        return RegionalSettings(
            languages: languages,
            region: region,
            timeZone: timeZone.map(RegionalTimeZone.identifier) ?? .automatic,
            effectiveTimeZone: timeZone ?? TimeZone.current.identifier,
            clock: clock,
            deviceTime: Date(),
            capabilities: RegionalCapabilities.iOSSimulator.with(
                supported: offered.map {
                    RegionalSupport(languages: $0.languages, regions: $0.regions, timeZones: $0.timeZones)
                }
            )
        )
    }

    public func applyRegionalChanges(
        _ changes: RegionalChanges,
        current: RegionalSettings,
        for context: ToolSessionContext
    ) async throws -> RegionalProviderOutcome {
        if let clock = changes.clock, !RegionalCapabilities.iOSSimulator.timeModes.contains(clock.mode) {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator runs on the Mac's clock; a custom time goes on the status bar only.",
                details: [
                    .init(key: "capability", value: ToolCapabilityID.regional.rawValue),
                    .init(key: "mode", value: clock.mode.rawValue),
                ]
            )
        }
        let udid = context.deviceID.nativeIdentifier
        for arguments in Self.preferenceWrites(changes, current: current) {
            let result = try await regionalEnvironment.spawn(udid, arguments)
            guard result.termination.succeeded else {
                throw IOSSimulatorRegionalEnvironment.failed("change the language or region", result: result)
            }
        }
        if let timeZone = changes.timeZone {
            let identifier: String? = switch timeZone {
            case .automatic: nil
            case .identifier(let identifier): identifier
            }
            try await regionalEnvironment.setTimeZone(identifier, deviceID: context.deviceID)
        }
        let restarts = changes.languages != nil || changes.region != nil || changes.timeZone != nil
        // Before the restart: the new SpringBoard reads the bar's time when it starts, and a change
        // sent while it restarts is lost (a cleared time stayed on the bar, iOS 27.2).
        try await applyStatusBarTime(changes, current: current, context: context)
        if restarts {
            try await regionalEnvironment.restartHomeScreen(udid: udid)
        }
        Self.regionalLogger.info(
            "Applied regional change device=\(context.deviceID.rawValue, privacy: .id) languages=\(changes.languages != nil, privacy: .public) region=\(changes.region != nil, privacy: .public) timeZone=\(changes.timeZone != nil, privacy: .public) clock=\(changes.clock != nil, privacy: .public)"
        )
        return RegionalProviderOutcome(restartedHomeScreen: restarts)
    }

    // MARK: - Status bar time

    /// Sets or clears the status bar time, or writes the one in place again in the device's new
    /// zone.
    private func applyStatusBarTime(
        _ changes: RegionalChanges,
        current: RegionalSettings,
        context: ToolSessionContext
    ) async throws {
        let timeZone = Self.statusBarTimeZone(changes, current: current)
        switch changes.clock {
        case let clock? where clock.mode == .statusBar:
            guard let customTime = clock.customTime else { return }
            try await statusBarClock.set(
                customTime,
                timeZone: timeZone,
                deviceID: context.deviceID,
                generation: context.generation
            )
        case let clock? where clock.mode == .automatic:
            guard current.clock.mode != .automatic else { return }
            try await statusBarClock.clear(deviceID: context.deviceID)
        case .some:
            return
        case nil:
            guard changes.timeZone != nil, current.clock.mode == .statusBar else { return }
            try await statusBarClock.reformat(timeZone: timeZone, deviceID: context.deviceID)
        }
    }

    /// The device's zone once `changes` are applied: the zone the bar shows the time in.
    static func statusBarTimeZone(_ changes: RegionalChanges, current: RegionalSettings) -> String {
        switch changes.timeZone {
        case .automatic?: TimeZone.current.identifier
        case .identifier(let identifier)?: identifier
        case nil: current.effectiveTimeZone
        }
    }

    // MARK: - Global preferences

    /// The guest's global domain as a property list (`defaults export -g -`): one crossing for
    /// both keys.
    private func globalPreferences(udid: String) async throws -> [String: Any] {
        let result = try await regionalEnvironment.spawn(udid, ["defaults", "export", "-g", "-"])
        guard result.termination.succeeded else {
            throw IOSSimulatorRegionalEnvironment.failed("read the language and region", result: result)
        }
        return try Self.globalPreferences(fromExport: result.standardOutput)
    }

    static func globalPreferences(fromExport output: String) throws -> [String: Any] {
        guard let data = output.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dictionary = plist as? [String: Any]
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The iOS Simulator's global preferences are not a property list.",
                details: [.init(key: "output", value: String(output.prefix(200)))]
            )
        }
        return dictionary
    }

    /// The languages, normalized, and the region of `AppleLocale` (or of the first language when
    /// the device has no `AppleLocale`). A device that never had a language chosen runs in English.
    static func languagesAndRegion(from preferences: [String: Any]) -> ([String], String?) {
        let raw = preferences["AppleLanguages"] as? [String] ?? []
        var languages: [String] = []
        for language in raw {
            do {
                let normalized = try RegionalValidation.normalizedLanguage(language)
                if !languages.contains(normalized) { languages.append(normalized) }
            } catch {
                regionalLogger.debug(
                    "Skipping a device language Trail does not take language=\(language, privacy: .private) cause=\(error: error)"
                )
            }
        }
        if languages.isEmpty {
            regionalLogger.debug("No AppleLanguages on the device; reporting English")
            languages = ["en"]
        }
        let region = (preferences["AppleLocale"] as? String).flatMap(RegionalValidation.region(fromAppleLocale:))
            ?? Locale.Language(identifier: languages[0]).region?.identifier
        return (languages, region)
    }

    /// The `defaults write` calls for `changes`: the language list, and `AppleLocale` whenever the
    /// first language or the region changes (the locale carries both).
    static func preferenceWrites(_ changes: RegionalChanges, current: RegionalSettings) -> [[String]] {
        var writes: [[String]] = []
        if let languages = changes.languages {
            writes.append(["defaults", "write", "-g", "AppleLanguages", "-array"] + languages)
        }
        if changes.languages != nil || changes.region != nil {
            let language = (changes.languages ?? current.languages).first ?? "en"
            let locale = RegionalValidation.appleLocale(language: language, region: changes.region ?? current.region)
            writes.append(["defaults", "write", "-g", "AppleLocale", "-string", locale])
        }
        return writes
    }
}
