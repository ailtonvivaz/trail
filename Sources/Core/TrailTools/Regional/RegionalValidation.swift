import Foundation
import TrailRuntime

/// Validation and normalization of regional values, the same for every client: a value the
/// device would not understand is rejected before Trail touches the device.
public enum RegionalValidation {
    /// Canonical BCP 47 ("pt_br" → "pt-BR", "zh-hans-cn" → "zh-Hans-CN"). Rejects a language code
    /// outside ISO 639, a script not in ISO 15924 form and a region outside ISO 3166 / UN M49.
    public static func normalizedLanguage(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "-")
        let components = Locale.Language.Components(identifier: trimmed)
        guard !trimmed.isEmpty,
              let code = components.languageCode,
              Locale.LanguageCode.isoLanguageCodes.contains(code)
        else {
            throw invalid("The language is not a known BCP 47 language.", key: "language", value: raw)
        }
        var parts = [code.identifier.lowercased()]
        if let script = components.script {
            // Foundation has no list of ISO 15924 scripts: four letters is the form.
            guard script.identifier.count == 4, script.identifier.allSatisfy(\.isLetter) else {
                throw invalid("The language's script is not a known ISO 15924 script.", key: "language", value: raw)
            }
            parts.append(script.identifier.prefix(1).uppercased() + script.identifier.dropFirst().lowercased())
        }
        if let region = components.region {
            parts.append(try normalizedRegion(region.identifier))
        }
        let canonical = parts.joined(separator: "-")
        // Anything past language-script-region (variants, extensions) is not a device language.
        guard canonical.caseInsensitiveCompare(trimmed) == .orderedSame else {
            throw invalid("Only language, script and region are accepted.", key: "language", value: raw)
        }
        return canonical
    }

    /// ISO 3166-1 alpha-2 ("br" → "BR") or a UN M49 area ("419").
    public static func normalizedRegion(_ raw: String) throws -> String {
        let candidate = raw.trimmingCharacters(in: .whitespaces).uppercased()
        guard Locale.Region.isoRegions.contains(Locale.Region(candidate)) else {
            throw invalid("The region is not a known ISO 3166 region.", key: "region", value: raw)
        }
        return candidate
    }

    /// An IANA identifier the system knows ("America/Sao_Paulo"), kept as asked: an alias such as
    /// "UTC" stays "UTC" (Foundation would answer "GMT"), which both platforms take.
    public static func validatedTimeZone(_ raw: String) throws -> String {
        let candidate = raw.trimmingCharacters(in: .whitespaces)
        let known = TimeZone.knownTimeZoneIdentifiers
        guard !candidate.isEmpty, let zone = TimeZone(identifier: candidate),
              known.contains(candidate) || known.contains(zone.identifier)
        else {
            throw invalid("The time zone is not a known IANA time zone.", key: "timeZone", value: raw)
        }
        return candidate
    }

    /// Validates `changes` against what the device can do and returns them normalized.
    public static func validated(
        _ changes: RegionalChanges,
        for capabilities: RegionalCapabilities
    ) throws -> RegionalChanges {
        guard !changes.isEmpty else {
            throw TrailError(code: .invalidArgument, message: "Nothing to change: no language, region, time zone or time.")
        }
        var result = RegionalChanges()
        if let languages = changes.languages {
            guard !languages.isEmpty else {
                throw TrailError(code: .invalidArgument, message: "The language list is empty.")
            }
            let normalized = try languages.map(normalizedLanguage)
            guard Set(normalized).count == normalized.count else {
                throw invalid("A language appears twice.", key: "languages", value: normalized.joined(separator: ","))
            }
            result.languages = normalized
        }
        if let region = changes.region {
            guard capabilities.regionIsIndependent else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "This platform takes the region from the first language; change the language instead.",
                    details: [.init(key: "platform", value: capabilities.platform.rawValue)]
                )
            }
            result.region = try normalizedRegion(region)
        }
        if let timeZone = changes.timeZone {
            switch timeZone {
            case .automatic: result.timeZone = .automatic
            case .identifier(let identifier): result.timeZone = .identifier(try validatedTimeZone(identifier))
            }
        }
        if let clock = changes.clock {
            guard capabilities.timeModes.contains(clock.mode) else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "This device does not take that time mode.",
                    details: [
                        .init(key: "mode", value: clock.mode.rawValue),
                        .init(key: "acceptedModes", value: capabilities.timeModes.map(\.rawValue).joined(separator: ",")),
                    ]
                )
            }
            result.clock = clock
        }
        return result
    }

    /// The iOS `AppleLocale` for a language and region: language and script from the language,
    /// region from `region` ("pt-BR" + "PT" → "pt_PT"; "zh-Hans" + "CN" → "zh-Hans_CN").
    public static func appleLocale(language: String, region: String?) -> String {
        let components = Locale.Language.Components(identifier: language)
        var base = components.languageCode?.identifier ?? language
        if let script = components.script { base += "-\(script.identifier)" }
        guard let region = region ?? components.region?.identifier else { return base }
        return "\(base)_\(region)"
    }

    /// The region of an iOS `AppleLocale` ("pt_BR" → "BR", "en_US@rg=gbzzzz" → "US").
    public static func region(fromAppleLocale appleLocale: String) -> String? {
        let withoutKeywords = appleLocale.split(separator: "@", maxSplits: 1).first.map(String.init) ?? appleLocale
        guard let separator = withoutKeywords.lastIndex(of: "_") else { return nil }
        let region = String(withoutKeywords[withoutKeywords.index(after: separator)...])
        return region.isEmpty ? nil : region.uppercased()
    }

    private static func invalid(_ message: String, key: String, value: String) -> TrailError {
        TrailError(code: .invalidArgument, message: message, details: [.init(key: key, value: value)])
    }
}
