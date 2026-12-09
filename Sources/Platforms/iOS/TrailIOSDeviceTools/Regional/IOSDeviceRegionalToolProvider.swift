import Foundation
import Synchronization
import TrailIOSDevice
import TrailLogging
import TrailRuntime
import TrailTools

/// How long a physical iPhone's regional change is waited for. The number comes from a probe on an
/// iPhone 17 Pro (iOS 27.3): SpringBoard restarted ~5 s after a language write.
struct IOSDeviceRegionalPacing: Sendable {
    /// After a language write: SpringBoard restarts and settles.
    var springBoardSettle: Duration = .seconds(8)

    static let standard = IOSDeviceRegionalPacing()
}

/// Language and region of a physical iPhone, over lockdown
/// (`com.apple.international`), no tunnel; its time zone is read (`TimeZone`) and never written. Like a physical Android device it asks nothing and keeps
/// no ledger: the change is the user's to make and to undo.
///
/// - Language: the device takes one (`Language`); more is refused. It restarts SpringBoard about 5 s later, which
///   ends the apps; the call waits for it and the toolbox reopens the app under test.
/// - Region (`Locale`): applied at once, no restart. A language change leaves it where it was.
/// - Time zone: read only. Lockdown answers a `TimeZone` write with success and iOS 27 ignores it in every case
///   (live: zone automatic on, off, or already manual), so a change of it is refused before any write
///   and the person changes it on the device. Trail never switches that setting.
extension IOSDeviceToolsProvider: RegionalToolProvider {
    private static let regionalLogger = TrailLogger(.ios, "device-regional")

    public func regionalSettings(for context: ToolSessionContext) async throws -> RegionalSettings {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        let now = now
        return try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceStateToolsConnection).self,
            capability: .regional,
            operation: "get",
            missing: .osVersion,
            kind: .read
        ) { connection in
            try await Self.readRegionalSettings(connection.regionalServices(), now: now())
        }
    }

    public func validateRegionalChanges(_ changes: RegionalChanges, current: RegionalSettings) throws {
        _ = try Self.validateRegional(changes, current: current, support: current.capabilities.supported)
    }

    public func applyRegionalChanges(
        _ changes: RegionalChanges,
        current: RegionalSettings,
        for context: ToolSessionContext
    ) async throws -> RegionalProviderOutcome {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        try Self.checkRegionalChanges(changes)
        return try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceStateToolsConnection).self,
            capability: .regional,
            operation: "set",
            missing: .osVersion,
            kind: .change
        ) { connection in
            try await Self.applyRegional(
                changes,
                current: current,
                services: connection.regionalServices(),
                pacing: .standard
            )
        }
    }

    // MARK: Steps (take the services, not the Session: tested with fakes)

    static func readRegionalSettings(
        _ services: any IOSDeviceRegionalServices,
        now: Date
    ) async throws -> RegionalSettings {
        let values = try await services.readRegional()
        guard let timeZone = values.timeZone else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The iPhone did not report its time zone."
            )
        }
        var language = "en"
        if let reported = values.language {
            do {
                language = try RegionalValidation.normalizedLanguage(reported)
            } catch {
                regionalLogger.debug("The iPhone's language is not one Trail takes; reporting English cause=\(error: error)")
            }
        } else {
            regionalLogger.debug("The iPhone did not report a language; reporting English")
        }
        let region = values.locale.flatMap(RegionalValidation.region(fromAppleLocale:))
            ?? Locale.Language(identifier: language).region?.identifier
        return RegionalSettings(
            languages: [language],
            region: region,
            // Lockdown reports the zone in effect, not whether the device sets it itself: always the identifier.
            timeZone: .identifier(timeZone),
            effectiveTimeZone: timeZone,
            clock: .automatic,
            deviceTime: now,
            capabilities: RegionalCapabilities.iOSDevice.with(supported: regionalSupport(from: values))
        )
    }

    /// What the iPhone lists (`SupportedLanguages`, `SupportedLocales`): its languages, and for each language the
    /// regions of its locales (`pt_BR`, `pt_PT` → `pt`: `BR`, `PT`). No time zone list: the zone is not settable.
    static func regionalSupport(from values: IOSDeviceRegionalValues) -> RegionalSupport? {
        var byLanguage: [String: [String]] = [:]
        for locale in values.supportedLocales ?? [] {
            let base = locale.split(separator: "@", maxSplits: 1).first.map(String.init) ?? locale
            guard let separator = base.lastIndex(of: "_") else { continue }
            // `zh_Hans_CN` keys as `zh-Hans`, the way a language is written everywhere else.
            let language = base[..<separator].replacingOccurrences(of: "_", with: "-")
            let region = String(base[base.index(after: separator)...])
            guard !language.isEmpty, !region.isEmpty else { continue }
            if !(byLanguage[language]?.contains(region) ?? false) { byLanguage[language, default: []].append(region) }
        }
        let regions = Set(byLanguage.values.joined()).sorted()
        let support = RegionalSupport(
            languages: values.supportedLanguages,
            regions: regions.isEmpty ? nil : regions,
            languageRegions: byLanguage.isEmpty ? nil : byLanguage.keys.sorted().map {
                RegionalLanguageRegions(language: $0, regions: byLanguage[$0] ?? [])
            }
        )
        return support.isEmpty ? nil : support
    }

    /// What this device cannot do, told before anything is written.
    static func checkRegionalChanges(_ changes: RegionalChanges) throws {
        if let languages = changes.languages, languages.count > 1 {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "A physical iPhone takes one language through Trail; pass a single language.",
                details: [
                    .init(key: "capability", value: ToolCapabilityID.regional.rawValue),
                    .init(key: "reason", value: "ios_device_single_language"),
                ]
            )
        }
        if changes.timeZone != nil {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "iOS does not let Trail change the time zone of a physical device. Change it on the device: "
                    + "Settings › General › Date & Time.",
                details: [
                    .init(key: "capability", value: ToolCapabilityID.regional.rawValue),
                    .init(key: "reason", value: "ios_device_time_zone_not_settable"),
                ]
            )
        }
    }

    /// The rules the device applies to a change, from what it lists (`support`): one language it offers (resolved the
    /// way it lists it) and a region it lists for the language. Returns the language and `Locale` to write. Shared by
    /// the apply (the device's own lists, read just now) and the preview (the lists in the settings read).
    static func validateRegional(
        _ changes: RegionalChanges,
        current: RegionalSettings,
        support: RegionalSupport?
    ) throws -> (language: String?, locale: String?) {
        try checkRegionalChanges(changes)
        let language = try changes.languages?.first.map { try resolveLanguage($0, supported: support?.languages) }
        // `Locale` carries language and region; a language change alone leaves it as the device has it.
        let locale = changes.region.map {
            RegionalValidation.appleLocale(language: language ?? current.languages.first ?? "en", region: $0)
        }
        if let locale, let languageRegions = support?.languageRegions {
            let offered = Set(languageRegions.flatMap { entry in
                entry.regions.map { RegionalValidation.appleLocale(language: entry.language, region: $0) }
            })
            if !offered.contains(locale) {
                throw unsupported(
                    "This iPhone does not offer that region with this language; pick a region it lists for the language "
                        + "or change the language too.",
                    reason: "ios_device_region_unsupported_for_language",
                    key: "locale",
                    value: locale
                )
            }
        }
        return (language, locale)
    }

    static func applyRegional(
        _ changes: RegionalChanges,
        current: RegionalSettings,
        services: any IOSDeviceRegionalServices,
        pacing: IOSDeviceRegionalPacing
    ) async throws -> RegionalProviderOutcome {
        try checkRegionalChanges(changes)
        // The device takes only the languages and locales it lists: both are checked before the first write (the same
        // rules as the preview's).
        let offered = changes.languages != nil || changes.region != nil ? try await services.readRegional() : nil
        let (language, locale) = try validateRegional(
            changes, current: current, support: offered.flatMap { regionalSupport(from: $0) }
        )
        if language != nil || locale != nil {
            do {
                try await write(services, language: language, locale: locale)
            } catch {
                // Language and region are two keys on the device: the language may have gone in before the region
                // failed, and SpringBoard then restarts under a caller that was told "failed".
                if let language, locale != nil, await languageWentIn(language, services: services) {
                    regionalLogger.notice("The language was written before the region failed cause=\(error: error)")
                    throw TrailError(
                        code: .actionOutcomeUnknown,
                        message: "The iPhone took the language but not the region; its home screen restarts. "
                            + "Read the settings again.",
                        details: [.init(key: "capability", value: ToolCapabilityID.regional.rawValue)]
                    )
                }
                throw error
            }
        }
        guard let language else {
            return .immediate
        }
        try await Task.sleep(for: pacing.springBoardSettle)
        let reported = try await services.readRegional().language.flatMap { try? RegionalValidation.normalizedLanguage($0) }
        guard reported == language else {
            regionalLogger.notice(
                "The iPhone reports another language after the change asked=\(language, privacy: .private) reported=\(reported ?? "none", privacy: .private)"
            )
            throw TrailError(
                code: .actionOutcomeUnknown,
                message: "The iPhone accepted the language but still reports another one; read the settings again.",
                details: [.init(key: "capability", value: ToolCapabilityID.regional.rawValue)]
            )
        }
        return RegionalProviderOutcome(restartedHomeScreen: true)
    }

    /// Whether the device now reports `language` (after a write that failed part of the way).
    private static func languageWentIn(_ language: String, services: any IOSDeviceRegionalServices) async -> Bool {
        do {
            return try await services.readRegional().language == language
        } catch {
            regionalLogger.debug("Could not read the language back after a failed change cause=\(error: error)")
            return false
        }
    }

    /// The language the device lists for `requested`: itself, or with the region dropped (`it-IT` is `it` on the
    /// iPhone, `zh-Hans-CN` is `zh-Hans`). `supported` is `nil` when the device did not say: the request goes as asked.
    static func resolveLanguage(_ requested: String, supported: [String]?) throws -> String {
        guard let supported else { return requested }
        var parts = requested.split(separator: "-").map(String.init)
        var candidate = requested
        while true {
            if supported.contains(candidate) { return candidate }
            guard parts.count > 1 else { break }
            parts.removeLast()
            candidate = parts.joined(separator: "-")
        }
        throw unsupported(
            "This iPhone does not offer that language.",
            reason: "ios_device_language_unsupported",
            key: "language",
            value: requested
        )
    }

    private static func unsupported(_ message: String, reason: String, key: String, value: String) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: message,
            details: [
                .init(key: "capability", value: ToolCapabilityID.regional.rawValue),
                .init(key: "reason", value: reason),
                .init(key: key, value: value),
            ]
        )
    }

    /// One write; the device's own refusal is told as such (not as a lost link).
    private static func write(
        _ services: any IOSDeviceRegionalServices,
        language: String?,
        locale: String?
    ) async throws {
        do {
            try await services.writeRegional(language: language, locale: locale)
        } catch IOSDeviceServiceFailure.refused(let detail) {
            throw unsupported(
                "The iPhone refused the change: \(detail)",
                reason: "ios_device_change_refused",
                key: "detail",
                value: detail
            )
        }
    }
}
