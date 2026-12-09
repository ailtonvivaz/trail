import Foundation
import TrailAndroidShared
import TrailLogging
import TrailRuntime
import TrailTools

/// Language, region, time zone and time of an Android device, emulator or physical.
///
/// Languages go through the Runner (it holds the permission to write the system locales); the
/// time zone and the clock through `adb shell`, whose shell identity may set both. Everything
/// applies live: no home screen restart and no app reopening. Android takes the region from the
/// first language, so the region is never changed on its own (`RegionalValidation` refuses it).
private let regionalLogger = TrailLogger(.android, "regional")

package struct RegionalShellEnvironment: Equatable {
    package let autoTimeZone: Bool
    package let autoTime: Bool
    package let timeZone: String
    package let deviceTime: Date
}

package extension AndroidToolsBacking {
    /// Shell separator between the four reads; a line no setting or property prints.
    static var regionalReadSeparator: String { "@@trail@@" }

    /// One shell call for the four reads: auto zone, auto time, zone property, epoch seconds.
    static var regionalReadScript: String {
        [
            "settings get global auto_time_zone",
            "settings get global auto_time",
            "getprop persist.sys.timezone",
            "date +%s",
        ].joined(separator: "; echo \(regionalReadSeparator); ")
    }

    func regionalCapability(runnerReady: Bool) -> ToolCapabilityAvailability {
        let diagnostic: SafeDiagnostic? = if adbExecutablePath == nil {
            hostToolDiagnostic ?? SafeDiagnostic(
                code: "android_adb_unavailable",
                message: "ADB is unavailable for Android time zone and time.",
                fields: [.init(key: "providerId", value: providerID)]
            )
        } else if !runnerReady {
            SafeDiagnostic(
                code: "android_regional_runner_unavailable",
                message: "The active Android Session does not expose the Runner language capability.",
                fields: [
                    .init(key: "providerId", value: providerID),
                    .init(key: "capability", value: ToolCapabilityID.regional.rawValue),
                ]
            )
        } else {
            nil
        }
        let status: ToolCapabilityStatus = diagnostic == nil ? .ready : .unavailable
        return ToolCapabilityAvailability(
            id: .regional,
            status: status,
            operations: ["get", "set"].map {
                ToolOperationAvailability(id: $0, status: status, diagnostic: diagnostic)
            },
            diagnostic: diagnostic
        )
    }

    func regionalSettings(for context: ToolSessionContext) async throws -> RegionalSettings {
        try validate(context)
        let rawLocales = try await context.access.withPlatformConnection(
            as: (any AndroidRunnerRegionalToolsConnection).self
        ) { connection in
            try await connection.readLocales()
        }
        let (languages, region) = Self.languagesAndRegion(from: rawLocales)
        let baseCapabilities: RegionalCapabilities = namespace == .androidDevice ? .androidDevice : .androidEmulator
        let supported = await regionalSupport(for: context)
        let instance = try await requireInstance(for: context)
        let output = try await runRegionalShell(
            Self.regionalReadScript,
            instance: instance,
            operation: "regional.read",
            context: context
        )
        let environment = try Self.parseRegionalEnvironment(output)
        return RegionalSettings(
            languages: languages,
            region: region,
            timeZone: environment.autoTimeZone ? .automatic : .identifier(environment.timeZone),
            effectiveTimeZone: environment.timeZone,
            clock: environment.autoTime
                ? .automatic
                : try RegionalClock(mode: .manual, customTime: environment.deviceTime),
            deviceTime: environment.deviceTime,
            capabilities: baseCapabilities.with(supported: supported)
        )
    }

    /// What the device itself offers, so the pickers list nothing it refuses. Android takes the region from
    /// the first language, hence no `regions` or `languageRegions`. A Runner that predates the call (or a
    /// failed read) leaves the lists out: the read of the settings must not fail for a picker's sake.
    private func regionalSupport(for context: ToolSessionContext) async -> RegionalSupport? {
        do {
            let supported = try await context.access.withPlatformConnection(
                as: (any AndroidRunnerRegionalToolsConnection).self
            ) { connection in
                try await connection.readSupportedRegional()
            }
            return RegionalSupport(languages: supported.languages, timeZones: supported.timeZones)
        } catch is CancellationError {
            return nil
        } catch {
            regionalLogger.debug(
                "Supported regional lists unavailable device=\(context.deviceID.rawValue, privacy: .id) error=\(String(describing: error), privacy: .private)"
            )
            return nil
        }
    }

    func validateRegionalChanges(_ changes: RegionalChanges, current _: RegionalSettings) throws {
        _ = try Self.validatedRegionalScript(changes)
    }

    func applyRegionalChanges(
        _ changes: RegionalChanges,
        current _: RegionalSettings,
        for context: ToolSessionContext
    ) async throws -> RegionalProviderOutcome {
        try validate(context)
        // Built before anything runs, so a bad zone or clock refuses the whole change.
        let script = try Self.validatedRegionalScript(changes)
        let instance = try await requireInstance(for: context)
        if let languages = changes.languages {
            let applied = try await context.access.withPlatformConnection(
                as: (any AndroidRunnerRegionalToolsConnection).self
            ) { connection in
                try await connection.writeLocales(languages)
            }
            regionalLogger.debug(
                "Device locales after the write device=\(context.deviceID.rawValue, privacy: .id) locales=\(applied.joined(separator: ","), privacy: .private)"
            )
        }
        if let script {
            _ = try await runRegionalShell(
                script,
                instance: instance,
                operation: "regional.write",
                context: context
            )
        }
        try await verifyEnvironmentBootFence(instance, operation: "regional.write", context: context)
        regionalLogger.info(
            "Applied regional change device=\(context.deviceID.rawValue, privacy: .id) languages=\(changes.languages != nil, privacy: .public) timeZone=\(changes.timeZone != nil, privacy: .public) clock=\(changes.clock != nil, privacy: .public)"
        )
        return RegionalProviderOutcome(restartedHomeScreen: false)
    }

    // MARK: - Shell

    /// Runs `script` in the device's shell. A failing command reports its own output: the shell's
    /// message ("Unknown time zone", a permission denial) is what the user can act on.
    private func runRegionalShell(
        _ script: String,
        instance: AndroidRunningInstance,
        operation: String,
        context: ToolSessionContext
    ) async throws -> String {
        let result = try await runEnvironmentADB(
            ["-s", instance.serial, "shell", script],
            operation: operation,
            context: context,
            outputLimitBytes: 64 * 1024,
            requireSuccess: false
        )
        guard result.termination.succeeded else {
            regionalLogger.debug(
                "Regional shell command failed operation=\(operation, privacy: .private) termination=\(String(describing: result.termination), privacy: .private) stderr=\(result.standardError, privacy: .private)"
            )
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android shell could not complete the \(operation) command.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "operation", value: operation),
                    .init(key: "output", value: String((result.standardError + result.standardOutput).prefix(300))),
                ]
            )
        }
        return result.standardOutput
    }

    // MARK: - Pure parts

    /// What an Android device refuses of `changes` before anything runs (the region, a bad zone or clock), and the
    /// shell script for the rest. The apply and the preview share it.
    static func validatedRegionalScript(_ changes: RegionalChanges) throws -> String? {
        if changes.region != nil {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Android takes the region from the first language; change the language instead.",
                details: [.init(key: "capability", value: ToolCapabilityID.regional.rawValue)]
            )
        }
        return try regionalWriteScript(changes)
    }

    /// The shell script for the time zone and clock of `changes` (nil when they carry none).
    /// Joined with `&&`: a failed step stops the rest.
    static func regionalWriteScript(_ changes: RegionalChanges) throws -> String? {
        var steps: [String] = []
        switch changes.timeZone {
        case .automatic?:
            steps.append("settings put global auto_time_zone 1")
        case .identifier(let identifier)?:
            // The identifier ends inside a shell string: only a known zone gets there.
            let zone = try RegionalValidation.validatedTimeZone(identifier)
            guard zone.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_+-/".contains($0)) }) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The time zone is not a known IANA time zone.",
                    details: [.init(key: "timeZone", value: identifier)]
                )
            }
            steps.append("settings put global auto_time_zone 0")
            steps.append("cmd alarm set-timezone \(AndroidShell.quote(zone))")
        case nil:
            break
        }
        if let clock = changes.clock {
            switch clock.mode {
            case .automatic:
                steps.append("settings put global auto_time 1")
            case .manual:
                guard let customTime = clock.customTime else {
                    throw TrailError(code: .invalidArgument, message: "This time mode needs a custom time.")
                }
                steps.append("settings put global auto_time 0")
                // A device that refuses the clock (an OEM without the shell's SET_TIME) goes back to
                // network time instead of staying on a manual clock nobody set; the change fails.
                steps.append(
                    "{ cmd alarm set-time \(Int64((customTime.timeIntervalSince1970 * 1000).rounded())) || { settings put global auto_time 1; false; }; }"
                )
            case .statusBar, .application:
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "This device does not take that time mode.",
                    details: [.init(key: "mode", value: clock.mode.rawValue)]
                )
            }
        }
        return steps.isEmpty ? nil : steps.joined(separator: " && ")
    }

    static func parseRegionalEnvironment(_ output: String) throws -> RegionalShellEnvironment {
        let parts = output.components(separatedBy: regionalReadSeparator)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count == 4, let seconds = TimeInterval(parts[3]) else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The Android shell answered the language and time read in an unexpected form.",
                details: [.init(key: "output", value: String(output.prefix(200)))]
            )
        }
        var timeZone = parts[2]
        if timeZone.isEmpty {
            regionalLogger.debug("The device has no persist.sys.timezone; reporting UTC")
            timeZone = "UTC"
        }
        return RegionalShellEnvironment(
            autoTimeZone: automaticSetting(parts[0], name: "auto_time_zone"),
            autoTime: automaticSetting(parts[1], name: "auto_time"),
            timeZone: timeZone,
            deviceTime: Date(timeIntervalSince1970: seconds)
        )
    }

    /// `settings get` prints `null` for a setting never written; Android's default is automatic.
    private static func automaticSetting(_ value: String, name: String) -> Bool {
        switch value {
        case "1": return true
        case "0": return false
        default:
            regionalLogger.debug(
                "Setting \(name, privacy: .private) is unset or unreadable; treating it as automatic value=\(value, privacy: .private)"
            )
            return true
        }
    }

    /// Drops BCP 47 extension and private-use subtags (`pt-BR-u-mu-celsius` becomes `pt-BR`):
    /// Android reports them, `RegionalValidation` does not take them.
    static func strippingLocaleExtensions(_ tag: String) -> String {
        let subtags = tag.split(whereSeparator: { $0 == "-" || $0 == "_" })
        // Index 0 is the language; a singleton after it starts the extensions.
        guard let cut = subtags.indices.dropFirst().first(where: { subtags[$0].count == 1 }) else {
            return tag
        }
        return subtags[..<cut].joined(separator: "-")
    }

    /// The device's locales, normalized (an invalid one is skipped), and the region of the first.
    static func languagesAndRegion(from raw: [String]) -> ([String], String?) {
        var languages: [String] = []
        for language in raw {
            do {
                let normalized = try RegionalValidation.normalizedLanguage(Self.strippingLocaleExtensions(language))
                if !languages.contains(normalized) { languages.append(normalized) }
            } catch {
                regionalLogger.debug(
                    "Skipping a device locale Trail does not take locale=\(language, privacy: .private) cause=\(error: error)"
                )
            }
        }
        if languages.isEmpty {
            regionalLogger.debug("No usable locale on the device; reporting English")
            languages = ["en"]
        }
        return (languages, Locale.Language(identifier: languages[0]).region?.identifier)
    }
}
