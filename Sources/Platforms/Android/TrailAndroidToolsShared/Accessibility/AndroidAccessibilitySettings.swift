import Foundation
import TrailAndroidShared
import TrailRuntime
import TrailTools

struct AndroidAccessibilityNativeSettingSnapshot: Sendable, Hashable {
    let key: AccessibilitySettingKey
    let semanticState: AccessibilitySettingState
    fileprivate let restoreOperations: [RestoreOperation]
    /// The steps the device offered when the snapshot was read, and its physical density; they
    /// validate and build a mutation but are not part of the native state compared on restore.
    fileprivate let mutationContext: MutationContext

    fileprivate typealias RestoreOperation = AndroidSettingRestoreOperation

    /// What the restore ledger stores for this setting (physical device).
    var ledgerRestore: AndroidAccessibilityRestore {
        AndroidAccessibilityRestore(setting: key.rawValue, operations: restoreOperations)
    }

    fileprivate struct MutationContext: Sendable {
        let descriptor: AccessibilitySettingDescriptor?
        let physicalDensity: Int?
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.key == rhs.key
            && lhs.semanticState == rhs.semanticState
            && lhs.restoreOperations == rhs.restoreOperations
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(key)
        hasher.combine(semanticState)
        hasher.combine(restoreOperations)
    }
}

/// `wm density` of the default display: the physical density and the override, when one is set.
package struct AndroidDisplayDensity: Hashable, Sendable {
    package let physical: Int
    package let override: Int?

    package var effective: Int { override ?? physical }
}

struct AndroidAccessibilitySettingsScope: Sendable, Hashable {
    let deviceID: DeviceID
    let sessionID: String
    let generation: UInt64
}

package actor AndroidAccessibilitySettingsRestoreStore {
    private static let maximumScopes = 64

    private var snapshots: [
        AndroidAccessibilitySettingsScope: [
            AccessibilitySettingKey: AndroidAccessibilityNativeSettingSnapshot
        ]
    ] = [:]
    private var scopeOrder: [AndroidAccessibilitySettingsScope] = []

    package init() {}

    func preserveIfAbsent(
        _ snapshot: AndroidAccessibilityNativeSettingSnapshot,
        for scope: AndroidAccessibilitySettingsScope,
    ) {
        if snapshots[scope] == nil {
            snapshots[scope] = [:]
            scopeOrder.append(scope)
            if scopeOrder.count > Self.maximumScopes {
                let evicted = scopeOrder.removeFirst()
                snapshots.removeValue(forKey: evicted)
            }
        }
        if snapshots[scope]?[snapshot.key] == nil {
            snapshots[scope]?[snapshot.key] = snapshot
        }
    }

    func snapshot(
        for key: AccessibilitySettingKey,
        in scope: AndroidAccessibilitySettingsScope,
    ) -> AndroidAccessibilityNativeSettingSnapshot? {
        snapshots[scope]?[key]
    }

    func remove(
        keys: Set<AccessibilitySettingKey>,
        from scope: AndroidAccessibilitySettingsScope,
    ) {
        guard var scoped = snapshots[scope] else { return }
        for key in keys {
            scoped.removeValue(forKey: key)
        }
        if scoped.isEmpty {
            snapshots.removeValue(forKey: scope)
            scopeOrder.removeAll { $0 == scope }
        } else {
            snapshots[scope] = scoped
        }
    }
}

/// Android projection (emulator and physical device) of the shared, platform-independent accessibility settings.
///
/// ADB serials are ephemeral, so every batch is fenced to the boot identity resolved for the
/// owning DeviceSession. Reads use one remote shell roundtrip; mutations prove the fence before
/// changing state and again before reporting a known outcome.
package struct AndroidAccessibilitySettingsController: Sendable {
    /// The shared settings Android has, in canonical order. Reduce transparency and button
    /// shapes are iOS-only and are absent, never reported as unsupported.
    package static let platformKeys: [AccessibilitySettingKey] = [
        .appearance, .textSize, .displaySize, .boldText, .increaseContrast, .reduceMotion,
        .invertColors, .colorFilter,
    ]

    /// Android Settings > Display size and text > Font size (`entryvalues_font_size`, API 34+).
    package static let fontScaleSteps: [Double] = [0.85, 1.0, 1.15, 1.3, 1.5, 1.8, 2.0]

    /// The device catalog: the platform's own steps, plus the current value when the device holds
    /// one between them (as Android Settings shows a custom display size), so the current value is
    /// always one of the steps and can be restored.
    package static func catalog(
        textSizes: [String],
        displaySizes: [String],
        physicalDensity: Int?,
    ) -> [AccessibilitySettingDescriptor] {
        let toggle = ["on", "off"]
        return [
            .init(
                key: .appearance,
                kind: .choice,
                acceptedValues: ["light", "dark"],
                note: "Android ui mode is reported as the effective light or dark appearance.",
            ),
            .init(
                key: .textSize,
                kind: .choice,
                acceptedValues: textSizes,
                note: "Android font_scale, as Settings > Font size offers it.",
            ),
            .init(
                key: .displaySize,
                kind: .choice,
                acceptedValues: displaySizes,
                note: physicalDensity.map {
                    "Android display density in dpi, as Settings > Display size offers it; "
                        + "\($0) is the physical default."
                } ?? "Android display density in dpi, as Settings > Display size offers it.",
            ),
            .init(
                key: .boldText,
                kind: .toggle,
                acceptedValues: toggle,
                note: "Uses Android 12+ font_weight_adjustment; open applications may require relaunch.",
            ),
            .init(
                key: .increaseContrast,
                kind: .toggle,
                acceptedValues: toggle,
                note: "Uses Android high-contrast text.",
            ),
            .init(
                key: .reduceMotion,
                kind: .toggle,
                acceptedValues: toggle,
                note: "Controls window, transition, and animator duration scales together.",
            ),
            .init(
                key: .invertColors,
                kind: .toggle,
                acceptedValues: toggle,
                note: "Uses Android color inversion.",
            ),
            .init(
                key: .colorFilter,
                kind: .choice,
                acceptedValues: ["none", "grayscale", "protanopia", "deuteranopia", "tritanopia"],
                note: "Uses Android accessibility daltonizer settings.",
            ),
        ]
    }

    package static let sectionMarkerPrefix = "__TRAIL_AX_SETTINGS_V1__:"

    private static let daltonizerCodeByValue = [
        "grayscale": "0",
        "protanopia": "11",
        "deuteranopia": "12",
        "tritanopia": "13",
    ]
    private static let colorFilterByDaltonizerCode = [
        "0": "grayscale",
        "11": "protanopia",
        "12": "deuteranopia",
        "13": "tritanopia",
    ]

    private let adbPath: String
    private let executor: any AndroidCommandExecuting
    private let commandTimeoutNanoseconds: UInt64
    private let serial: String
    private let expectedBootIdentity: String

    package init(
        adbPath: String,
        executor: any AndroidCommandExecuting,
        commandTimeoutNanoseconds: UInt64,
        instance: AndroidRunningInstance,
    ) {
        self.init(
            adbPath: adbPath,
            executor: executor,
            commandTimeoutNanoseconds: commandTimeoutNanoseconds,
            serial: instance.serial,
            expectedBootIdentity: instance.bootIdentity,
        )
    }

    package init(
        adbPath: String,
        executor: any AndroidCommandExecuting,
        commandTimeoutNanoseconds: UInt64,
        serial: String,
        expectedBootIdentity: String,
    ) {
        self.adbPath = adbPath
        self.executor = executor
        self.commandTimeoutNanoseconds = commandTimeoutNanoseconds
        self.serial = serial
        self.expectedBootIdentity = expectedBootIdentity.lowercased()
    }

    package func read(
        mode: AccessibilitySettingsReadMode,
    ) async throws -> AccessibilitySettingsPayload {
        let keys = mode == .fast
            ? Self.platformKeys.filter(\.isFastHostSetting)
            : Self.platformKeys
        // Text and display sizes are probed on every read: their steps are the catalog's.
        let observation = try await readObservation(
            keys,
            catalogKeys: [.textSize, .displaySize],
        )
        return try AccessibilitySettingsPayload(
            mode: mode,
            catalog: Self.catalog(sections: observation.batch.sections),
            settings: observation.states,
        )
    }

    package func readSetting(
        _ key: AccessibilitySettingKey,
    ) async throws -> AccessibilitySettingState {
        try Self.requirePlatformKey(key)
        guard let state = try await readObservation([key]).states.first else {
            throw transportUnavailable(
                operation: "accessibility-settings.read",
                message: "Android accessibility settings returned no state.",
            )
        }
        return state
    }

    package func apply(
        key: AccessibilitySettingKey,
        value: String,
    ) async throws -> AccessibilitySettingMutationPayload {
        try await setAndConfirm(key: key, value: value)
    }

    func setAndConfirm(
        key: AccessibilitySettingKey,
        value: String,
    ) async throws -> AccessibilitySettingMutationPayload {
        let previousSnapshot = try await captureNativeSetting(key)
        return try await setAndConfirm(
            key: key,
            value: value,
            previousSnapshot: previousSnapshot,
        )
    }

    func setAndConfirm(
        key: AccessibilitySettingKey,
        value: String,
        previousSnapshot: AndroidAccessibilityNativeSettingSnapshot,
    ) async throws -> AccessibilitySettingMutationPayload {
        try Self.requirePlatformKey(key)
        guard previousSnapshot.key == key else {
            throw TrailError(
                code: .invalidArgument,
                message: "The Android accessibility native snapshot does not match the setting.",
                details: [.init(key: "setting", value: key.rawValue)],
            )
        }
        let previous = previousSnapshot.semanticState
        guard previous.supported else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: previous.reason ?? "The Android accessibility setting is unavailable.",
                details: [
                    .init(key: "setting", value: key.rawValue),
                    .init(key: "serial", value: serial),
                ],
            )
        }
        try AccessibilitySettingsCatalog.validate(
            key: key,
            value: value,
            in: previousSnapshot.mutationContext.descriptor.map { [$0] } ?? [],
        )
        let command = try Self.mutationCommand(
            for: key,
            value: value,
            physicalDensity: previousSnapshot.mutationContext.physicalDensity,
        )
        try await executeMutation(command, key: key)
        let current = try await readSetting(key)
        guard current.supported, current.value == value else {
            throw uncertainMutation(
                key: key,
                expectedValue: value,
                actualValue: current.value ?? "unsupported",
            )
        }
        return AccessibilitySettingMutationPayload(previous: previous, current: current)
    }

    func captureNativeSetting(
        _ key: AccessibilitySettingKey,
    ) async throws -> AndroidAccessibilityNativeSettingSnapshot {
        try Self.requirePlatformKey(key)
        let observation = try await readObservation([key])
        guard let state = observation.states.first, state.supported else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: observation.states.first?.reason
                    ?? "The Android accessibility native setting is unavailable.",
                details: [.init(key: "setting", value: key.rawValue)],
            )
        }
        return try Self.nativeSnapshot(
            key: key,
            semanticState: state,
            batch: observation.batch,
        )
    }

    func restoreNativeSetting(
        _ snapshot: AndroidAccessibilityNativeSettingSnapshot,
    ) async throws -> AccessibilitySettingState {
        let current = try await captureNativeSetting(snapshot.key)
        guard current != snapshot else { return current.semanticState }

        try await executeMutation(
            Self.restoreCommand(for: snapshot),
            key: snapshot.key,
        )
        let confirmed = try await captureNativeSetting(snapshot.key)
        guard confirmed == snapshot else {
            throw uncertainMutation(
                key: snapshot.key,
                expectedValue: "native-snapshot",
                actualValue: "native-confirmation-mismatch",
            )
        }
        return confirmed.semanticState
    }

    package static func requirePlatformKey(_ key: AccessibilitySettingKey) throws {
        guard platformKeys.contains(key) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Android has no such accessibility setting.",
                details: [.init(key: "setting", value: key.rawValue)],
            )
        }
    }

    /// The Settings step a raw `font_scale` lands on, written as Android shows it (`1.15x`); a
    /// value between steps keeps its own ratio (`1.6x`). Null is the platform default, `1x`.
    package static func textSize(for rawFontScale: String) -> String? {
        let raw = rawFontScale.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty || raw == "null" { return fontScaleLabel(1.0) }
        guard let ratio = Double(raw), ratio.isFinite, ratio > 0 else { return nil }
        return fontScaleLabel(ratio)
    }

    package static func fontScaleLabel(_ ratio: Double) -> String {
        // `font_scale` is a Java float: 1.15 reads back as 1.15000004.
        let snapped = fontScaleSteps.first { abs($0 - ratio) < 0.0005 } ?? ratio
        return String(format: "%g", snapped) + "x"
    }

    /// The `font_scale` a text-size value writes.
    package static func fontScale(for value: String) -> String? {
        guard value.hasSuffix("x"),
              let ratio = Double(value.dropLast()),
              ratio.isFinite,
              ratio > 0
        else { return nil }
        return String(format: "%g", ratio)
    }

    /// The text sizes Android Settings offers, with a ratio between steps kept in order.
    package static func textSizes(current: String?) -> [String] {
        var ratios = fontScaleSteps
        if let current, let raw = fontScale(for: current), let ratio = Double(raw),
           !fontScaleSteps.contains(where: { abs($0 - ratio) < 0.0005 })
        {
            ratios.append(ratio)
            ratios.sort()
        }
        return ratios.map(fontScaleLabel)
    }

    /// The densities Android Settings > Display size offers for a display, in increasing order.
    ///
    /// Mirrors SettingsLib `DisplayDensityUtils` in single precision, as Java computes it: one
    /// smaller step at 0.85x, the physical default, and up to three larger steps bounded by 1.5x
    /// and by a minimum width of 320dp. Each density is truncated to an even integer.
    package static func displayDensitySteps(
        defaultDensity: Int,
        minimumDimensionPixels: Int,
    ) -> [Int] {
        guard defaultDensity > 0, minimumDimensionPixels > 0 else { return [] }
        let minScale: Float = 0.85
        let maxScaleLimit: Float = 1.5
        let minScaleInterval: Float = 0.09
        let maxDensity = 160 * minimumDimensionPixels / 320
        let maxScale = min(maxScaleLimit, Float(maxDensity) / Float(defaultDensity))
        let numLarger = Int(min(max((maxScale - 1) / minScaleInterval, 0), 3))
        let numSmaller = Int(min(max((1 - minScale) / minScaleInterval, 0), 1))
        let density = Float(defaultDensity)
        var values: [Int] = []
        if numSmaller > 0 {
            let interval = (1 - minScale) / Float(numSmaller)
            for index in stride(from: numSmaller - 1, through: 0, by: -1) {
                values.append(Int(density * (1 - Float(index + 1) * interval)) & ~1)
            }
        }
        values.append(defaultDensity)
        if numLarger > 0 {
            let interval = (maxScale - 1) / Float(numLarger)
            for index in 0 ..< numLarger {
                values.append(Int(density * (1 + Float(index + 1) * interval)) & ~1)
            }
        }
        return values
    }

    /// The display sizes the device offers, with an override between steps kept in order; nil
    /// when the density or the physical size cannot be read.
    package static func displaySizes(
        density: AndroidDisplayDensity?,
        minimumDimensionPixels: Int?,
    ) -> [String]? {
        guard let density, let minimumDimensionPixels else { return nil }
        var steps = displayDensitySteps(
            defaultDensity: density.physical,
            minimumDimensionPixels: minimumDimensionPixels,
        )
        guard !steps.isEmpty else { return nil }
        if !steps.contains(density.effective) {
            steps.append(density.effective)
            steps.sort()
        }
        return steps.map(String.init)
    }

    /// Parses `wm density`: `Physical density: 420` and, when set, `Override density: 480`.
    package static func parseDisplayDensity(_ output: String?) -> AndroidDisplayDensity? {
        guard let output else { return nil }
        var physical: Int?
        var override: Int?
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let label = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            let value = Int(parts[1].trimmingCharacters(in: .whitespaces))
            switch label {
            case "physical density": physical = value
            case "override density": override = value
            default: continue
            }
        }
        guard let physical, physical > 0 else { return nil }
        return AndroidDisplayDensity(physical: physical, override: override.flatMap { $0 > 0 ? $0 : nil })
    }

    /// The smaller side of `wm size`'s `Physical size: 1080x2400`.
    package static func parsePhysicalMinimumDimension(_ output: String?) -> Int? {
        guard let output else { return nil }
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "physical size"
            else { continue }
            let dimensions = parts[1].trimmingCharacters(in: .whitespaces)
                .split(separator: "x")
                .compactMap { Int($0) }
            guard dimensions.count == 2, dimensions.allSatisfy({ $0 > 0 }) else { return nil }
            return dimensions.min()
        }
        return nil
    }

    package static func mutationCommand(
        for key: AccessibilitySettingKey,
        value: String,
        physicalDensity: Int? = nil,
    ) throws -> String {
        try requirePlatformKey(key)
        switch key {
        case .appearance:
            return "cmd uimode night \(value == "dark" ? "yes" : "no")"
        case .textSize:
            guard let scale = fontScale(for: value) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The Android text-size projection is unavailable.",
                    details: [.init(key: "value", value: value)],
                )
            }
            return "settings put system font_scale \(scale)"
        case .displaySize:
            guard let density = Int(value), density > 0, let physicalDensity else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The Android display-size density is unavailable.",
                    details: [.init(key: "value", value: value)],
                )
            }
            // Settings clears the override when the default is chosen; so does Trail.
            return density == physicalDensity ? "wm density reset" : "wm density \(density)"
        case .invertColors:
            return "settings put secure accessibility_display_inversion_enabled "
                + (value == "on" ? "1" : "0")
        case .boldText:
            return "settings put secure font_weight_adjustment \(value == "on" ? "300" : "0")"
        case .increaseContrast:
            return "settings put secure high_text_contrast_enabled \(value == "on" ? "1" : "0")"
        case .reduceMotion:
            let scale = value == "on" ? "0" : "1"
            return [
                "settings put global window_animation_scale \(scale)",
                "settings put global transition_animation_scale \(scale)",
                "settings put global animator_duration_scale \(scale)",
            ].joined(separator: " && ")
        case .colorFilter:
            if value == "none" {
                return "settings put secure accessibility_display_daltonizer_enabled 0"
            }
            guard let code = daltonizerCodeByValue[value] else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The Android color-filter projection is unavailable.",
                    details: [.init(key: "value", value: value)],
                )
            }
            return "settings put secure accessibility_display_daltonizer \(code)"
                + " && settings put secure accessibility_display_daltonizer_enabled 1"
        case .reduceTransparency, .buttonShapes:
            preconditionFailure("Settings Android lacks are rejected before command construction")
        }
    }

    private func readObservation(
        _ keys: [AccessibilitySettingKey],
        catalogKeys: [AccessibilitySettingKey] = [],
    ) async throws -> ReadObservation {
        let probes = Self.readProbes(
            for: Self.platformKeys.filter { keys.contains($0) || catalogKeys.contains($0) },
        )
        let result = try await run(
            script: Self.readScript(
                probes: probes,
                expectedBootIdentity: expectedBootIdentity,
            ),
            operation: "accessibility-settings.read",
        )
        let batch = Self.parseBatchOutput(result.standardOutput)
        try verifyReadFence(batch, result: result)

        var states: [AccessibilitySettingState] = []
        states.reserveCapacity(keys.count)
        for key in keys {
            try states.append(Self.settingState(for: key, sections: batch.sections))
        }
        return ReadObservation(states: states, batch: batch)
    }

    private func executeMutation(
        _ mutationCommand: String,
        key: AccessibilitySettingKey,
    ) async throws {
        let result = try await run(
            script: Self.mutationScript(
                command: mutationCommand,
                expectedBootIdentity: expectedBootIdentity,
            ),
            operation: "accessibility-settings.mutate",
        )
        let batch = Self.parseBatchOutput(result.standardOutput)

        guard let actualBefore = Self.normalizedBootIdentity(batch.sections[Section.bootBefore])
        else {
            throw TrailError(
                code: .deviceChanged,
                message: "The Android boot identity could not be proven before mutation.",
                retryable: true,
                details: [
                    .init(key: "setting", value: key.rawValue),
                    .init(key: "serial", value: serial),
                    .init(key: "expectedBootIdentity", value: expectedBootIdentity),
                ],
            )
        }
        guard actualBefore == expectedBootIdentity else {
            throw deviceChanged(actualBootIdentity: actualBefore)
        }
        guard batch.seenSections.contains(Section.mutationBegin) else {
            throw TrailError(
                code: .deviceChanged,
                message: "The Android mutation did not pass its boot fence.",
                retryable: true,
                details: [
                    .init(key: "setting", value: key.rawValue),
                    .init(key: "serial", value: serial),
                ],
            )
        }

        guard let actualAfter = Self.normalizedBootIdentity(batch.sections[Section.bootAfter]),
              actualAfter == expectedBootIdentity,
              batch.sawEnd,
              Int(batch.sections[Section.mutationStatus] ?? "") == 0,
              result.termination.succeeded
        else {
            throw uncertainMutation(
                key: key,
                expectedValue: "boot:\(expectedBootIdentity)",
                actualValue: batch.sections[Section.bootAfter] ?? "unproven",
            )
        }
    }

    private func verifyReadFence(
        _ batch: ParsedBatch,
        result: AndroidCommandResult,
    ) throws {
        guard let actualBefore = Self.normalizedBootIdentity(batch.sections[Section.bootBefore])
        else {
            throw transportUnavailable(
                operation: "accessibility-settings.read",
                message: "The Android boot identity could not be read.",
            )
        }
        guard actualBefore == expectedBootIdentity else {
            throw deviceChanged(actualBootIdentity: actualBefore)
        }
        guard result.termination.succeeded, batch.sawEnd else {
            throw transportUnavailable(
                operation: "accessibility-settings.read",
                message: "The Android accessibility settings batch failed.",
            )
        }
        guard let actualAfter = Self.normalizedBootIdentity(batch.sections[Section.bootAfter]),
              actualAfter == expectedBootIdentity
        else {
            throw deviceChanged(
                actualBootIdentity: batch.sections[Section.bootAfter] ?? "unproven",
            )
        }
    }

    private func run(
        script: String,
        operation: String,
    ) async throws -> AndroidCommandResult {
        do {
            return try await executor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: ["-s", serial, "shell", script],
                ),
                timeoutNanoseconds: commandTimeoutNanoseconds,
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TrailError {
            throw error
        } catch {
            throw transportUnavailable(
                operation: operation,
                message: "The Android accessibility settings command could not be executed.",
            )
        }
    }

    private func transportUnavailable(operation: String, message: String) -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: message,
            retryable: true,
            details: [
                .init(key: "operation", value: operation),
                .init(key: "serial", value: serial),
            ],
        )
    }

    private func deviceChanged(actualBootIdentity: String) -> TrailError {
        TrailError(
            code: .deviceChanged,
            message: "The Android boot identity changed during accessibility settings.",
            retryable: true,
            details: [
                .init(key: "serial", value: serial),
                .init(key: "expectedBootIdentity", value: expectedBootIdentity),
                .init(key: "actualBootIdentity", value: actualBootIdentity),
            ],
        )
    }

    private func uncertainMutation(
        key: AccessibilitySettingKey,
        expectedValue: String,
        actualValue: String,
    ) -> TrailError {
        TrailError(
            code: .actionOutcomeUnknown,
            message: "The Android accessibility setting mutation outcome could not be proven.",
            retryable: true,
            details: [
                .init(key: "setting", value: key.rawValue),
                .init(key: "serial", value: serial),
                .init(key: "expected", value: expectedValue),
                .init(key: "actual", value: actualValue),
            ],
        )
    }
}

private extension AndroidAccessibilitySettingsController {
    enum Section {
        static let bootBefore = "boot.before"
        static let bootAfter = "boot.after"
        static let mutationBegin = "mutation.begin"
        static let mutationStatus = "mutation.status"
        static let appearance = "appearance"
        static let textSize = "text-size"
        static let boldText = "bold-text"
        static let sdkLevel = "sdk-level"
        static let increaseContrast = "increase-contrast"
        static let windowAnimation = "window-animation-scale"
        static let transitionAnimation = "transition-animation-scale"
        static let animatorDuration = "animator-duration-scale"
        static let daltonizerEnabled = "daltonizer-enabled"
        static let daltonizer = "daltonizer"
        static let displayDensity = "display-density"
        static let displaySize = "display-physical-size"
        static let invertColors = "invert-colors"
        static let end = "end"
    }

    struct ReadProbe {
        let section: String
        let command: String
    }

    struct ParsedBatch {
        let sections: [String: String]
        let seenSections: Set<String>
        let sawEnd: Bool
    }

    struct ReadObservation {
        let states: [AccessibilitySettingState]
        let batch: ParsedBatch
    }

    static func catalog(sections: [String: String]) -> [AccessibilitySettingDescriptor] {
        let density = parseDisplayDensity(sections[Section.displayDensity])
        return catalog(
            textSizes: textSizes(current: sections[Section.textSize].flatMap(textSize(for:))),
            displaySizes: displaySizes(sections: sections) ?? [],
            physicalDensity: density?.physical,
        )
    }

    static func displaySizes(sections: [String: String]) -> [String]? {
        displaySizes(
            density: parseDisplayDensity(sections[Section.displayDensity]),
            minimumDimensionPixels: parsePhysicalMinimumDimension(sections[Section.displaySize]),
        )
    }

    static func readProbes(for keys: [AccessibilitySettingKey]) -> [ReadProbe] {
        var probes: [ReadProbe] = []
        for key in keys {
            switch key {
            case .appearance:
                probes.append(.init(section: Section.appearance, command: "cmd uimode night"))
            case .textSize:
                probes.append(
                    .init(section: Section.textSize, command: "settings get system font_scale"),
                )
            case .displaySize:
                probes.append(contentsOf: [
                    .init(section: Section.displayDensity, command: "wm density"),
                    .init(section: Section.displaySize, command: "wm size"),
                ])
            case .invertColors:
                probes.append(
                    .init(
                        section: Section.invertColors,
                        command: "settings get secure accessibility_display_inversion_enabled",
                    ),
                )
            case .boldText:
                probes.append(contentsOf: [
                    .init(
                        section: Section.boldText,
                        command: "settings get secure font_weight_adjustment",
                    ),
                    // An unset font_weight_adjustment means "off" where the setting exists
                    // (Android 12, API 31+), and "no such setting" before it.
                    .init(section: Section.sdkLevel, command: "getprop ro.build.version.sdk"),
                ])
            case .increaseContrast:
                probes.append(
                    .init(
                        section: Section.increaseContrast,
                        command: "settings get secure high_text_contrast_enabled",
                    ),
                )
            case .reduceMotion:
                probes.append(contentsOf: [
                    .init(
                        section: Section.windowAnimation,
                        command: "settings get global window_animation_scale",
                    ),
                    .init(
                        section: Section.transitionAnimation,
                        command: "settings get global transition_animation_scale",
                    ),
                    .init(
                        section: Section.animatorDuration,
                        command: "settings get global animator_duration_scale",
                    ),
                ])
            case .colorFilter:
                probes.append(contentsOf: [
                    .init(
                        section: Section.daltonizerEnabled,
                        command: "settings get secure accessibility_display_daltonizer_enabled",
                    ),
                    .init(
                        section: Section.daltonizer,
                        command: "settings get secure accessibility_display_daltonizer",
                    ),
                ])
            case .reduceTransparency, .buttonShapes:
                continue
            }
        }
        return probes
    }

    static func nativeSnapshot(
        key: AccessibilitySettingKey,
        semanticState: AccessibilitySettingState,
        batch: ParsedBatch,
    ) throws -> AndroidAccessibilityNativeSettingSnapshot {
        let operations: [AndroidAccessibilityNativeSettingSnapshot.RestoreOperation]
        switch key {
        case .appearance:
            let output = try requiredNativeSection(Section.appearance, key: key, batch: batch)
            guard let mode = nativeNightMode(output) else {
                throw nativeSnapshotUnavailable(key: key, nativeSetting: "cmd uimode night")
            }
            operations = [.uiModeNight(mode)]
        case .textSize:
            operations = try [
                .setting(
                    namespace: "system",
                    name: "font_scale",
                    value: numericNativeValue(
                        requiredNativeSection(Section.textSize, key: key, batch: batch),
                        key: key,
                        nativeSetting: "font_scale",
                    ),
                ),
            ]
        case .displaySize:
            guard let density = parseDisplayDensity(
                try requiredNativeSection(Section.displayDensity, key: key, batch: batch),
            ) else {
                throw nativeSnapshotUnavailable(key: key, nativeSetting: "wm density")
            }
            operations = [.wmDensity(density.override)]
        case .invertColors:
            operations = try [
                .setting(
                    namespace: "secure",
                    name: "accessibility_display_inversion_enabled",
                    value: numericNativeValue(
                        requiredNativeSection(Section.invertColors, key: key, batch: batch),
                        key: key,
                        nativeSetting: "accessibility_display_inversion_enabled",
                    ),
                ),
            ]
        case .boldText:
            operations = try [
                .setting(
                    namespace: "secure",
                    name: "font_weight_adjustment",
                    value: numericNativeValue(
                        requiredNativeSection(Section.boldText, key: key, batch: batch),
                        key: key,
                        nativeSetting: "font_weight_adjustment",
                    ),
                ),
            ]
        case .increaseContrast:
            operations = try [
                .setting(
                    namespace: "secure",
                    name: "high_text_contrast_enabled",
                    value: numericNativeValue(
                        requiredNativeSection(Section.increaseContrast, key: key, batch: batch),
                        key: key,
                        nativeSetting: "high_text_contrast_enabled",
                    ),
                ),
            ]
        case .reduceMotion:
            operations = try [
                (Section.windowAnimation, "window_animation_scale"),
                (Section.transitionAnimation, "transition_animation_scale"),
                (Section.animatorDuration, "animator_duration_scale"),
            ].map { section, name in
                try .setting(
                    namespace: "global",
                    name: name,
                    value: numericNativeValue(
                        requiredNativeSection(section, key: key, batch: batch),
                        key: key,
                        nativeSetting: name,
                    ),
                )
            }
        case .colorFilter:
            operations = try [
                (Section.daltonizer, "accessibility_display_daltonizer"),
                (Section.daltonizerEnabled, "accessibility_display_daltonizer_enabled"),
            ].map { section, name in
                try .setting(
                    namespace: "secure",
                    name: name,
                    value: numericNativeValue(
                        requiredNativeSection(section, key: key, batch: batch),
                        key: key,
                        nativeSetting: name,
                    ),
                )
            }
        case .reduceTransparency, .buttonShapes:
            throw nativeSnapshotUnavailable(key: key, nativeSetting: key.rawValue)
        }
        return AndroidAccessibilityNativeSettingSnapshot(
            key: key,
            semanticState: semanticState,
            restoreOperations: operations,
            mutationContext: .init(
                descriptor: catalog(sections: batch.sections).first { $0.key == key },
                physicalDensity: parseDisplayDensity(batch.sections[Section.displayDensity])?.physical,
            ),
        )
    }

    static func restoreCommand(
        for snapshot: AndroidAccessibilityNativeSettingSnapshot,
    ) -> String {
        snapshot.ledgerRestore.command
    }

    static func requiredNativeSection(
        _ section: String,
        key: AccessibilitySettingKey,
        batch: ParsedBatch,
    ) throws -> String {
        guard batch.seenSections.contains(section) else {
            throw nativeSnapshotUnavailable(key: key, nativeSetting: section)
        }
        return batch.sections[section] ?? ""
    }

    static func numericNativeValue(
        _ raw: String,
        key: AccessibilitySettingKey,
        nativeSetting: String,
    ) throws -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || value == "null" { return nil }
        guard value.utf8.count <= 64,
              let number = Double(value),
              number.isFinite
        else {
            throw nativeSnapshotUnavailable(key: key, nativeSetting: nativeSetting)
        }
        return value
    }

    static func nativeNightMode(_ output: String) -> String? {
        for line in output.lowercased().split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines) == "night mode"
            else { continue }
            let mode = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            if mode == "yes" || mode == "no" || mode == "auto" {
                return mode
            }
        }
        return nil
    }

    static func nativeSnapshotUnavailable(
        key: AccessibilitySettingKey,
        nativeSetting: String,
    ) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "The exact Android accessibility setting cannot be captured for restoration.",
            details: [
                .init(key: "setting", value: key.rawValue),
                .init(key: "nativeSetting", value: nativeSetting),
            ],
        )
    }

    static func readScript(
        probes: [ReadProbe],
        expectedBootIdentity: String,
    ) -> String {
        var lines = [
            "set -e",
            marker(Section.bootBefore),
            "trail_boot_before=$(cat /proc/sys/kernel/random/boot_id)",
            "printf '%s\\n' \"$trail_boot_before\"",
            "if [ \"$trail_boot_before\" != \(shellQuote(expectedBootIdentity)) ]; then exit 91; fi",
        ]
        for probe in probes {
            lines.append(marker(probe.section))
            lines.append(probe.command)
        }
        lines.append(contentsOf: [
            marker(Section.bootAfter),
            "cat /proc/sys/kernel/random/boot_id",
            marker(Section.end),
        ])
        return lines.joined(separator: "; ")
    }

    static func mutationScript(
        command: String,
        expectedBootIdentity: String,
    ) -> String {
        [
            "set -e",
            marker(Section.bootBefore),
            "trail_boot_before=$(cat /proc/sys/kernel/random/boot_id)",
            "printf '%s\\n' \"$trail_boot_before\"",
            "if [ \"$trail_boot_before\" != \(shellQuote(expectedBootIdentity)) ]; then exit 91; fi",
            "set +e",
            marker(Section.mutationBegin),
            "sh -c \(shellQuote(command))",
            "trail_mutation_status=$?",
            marker(Section.mutationStatus),
            "printf '%s\\n' \"$trail_mutation_status\"",
            marker(Section.bootAfter),
            "cat /proc/sys/kernel/random/boot_id",
            "trail_boot_after_status=$?",
            marker(Section.end),
            "if [ \"$trail_mutation_status\" -ne 0 ] || [ \"$trail_boot_after_status\" -ne 0 ]; "
                + "then exit 92; fi",
        ].joined(separator: "; ")
    }

    static func marker(_ section: String) -> String {
        "printf '%s\\n' \(shellQuote(sectionMarkerPrefix + section))"
    }

    static func shellQuote(_ value: String) -> String {
        AndroidShell.quote(value)
    }

    static func parseBatchOutput(_ output: String) -> ParsedBatch {
        var sections: [String: String] = [:]
        var seenSections: Set<String> = []
        var currentSection: String?
        var currentLines: [Substring] = []
        var sawEnd = false

        func flush() {
            guard let currentSection else { return }
            sections[currentSection] = currentLines.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = String(line)
            if text.hasPrefix(sectionMarkerPrefix) {
                flush()
                let section = String(text.dropFirst(sectionMarkerPrefix.count))
                seenSections.insert(section)
                currentLines.removeAll(keepingCapacity: true)
                if section == Section.end {
                    currentSection = nil
                    sawEnd = true
                } else {
                    currentSection = section
                }
            } else if currentSection != nil {
                currentLines.append(line)
            }
        }
        flush()
        return ParsedBatch(sections: sections, seenSections: seenSections, sawEnd: sawEnd)
    }

    static func settingState(
        for key: AccessibilitySettingKey,
        sections: [String: String],
    ) throws -> AccessibilitySettingState {
        switch key {
        case .appearance:
            guard let value = effectiveAppearance(sections[Section.appearance]) else {
                return try unreadableState(key, nativeSetting: "cmd uimode night")
            }
            return try AccessibilitySettingState(key: key, value: value, supported: true)
        case .textSize:
            guard let value = textSize(for: sections[Section.textSize] ?? "null") else {
                return try unreadableState(key, nativeSetting: "font_scale")
            }
            return try AccessibilitySettingState(key: key, value: value, supported: true)
        case .displaySize:
            // Only a density the catalog can offer is reported, so the value is always a step.
            guard let density = parseDisplayDensity(sections[Section.displayDensity]),
                  displaySizes(sections: sections) != nil
            else { return try unreadableState(key, nativeSetting: "wm density") }
            return try AccessibilitySettingState(
                key: key,
                value: String(density.effective),
                supported: true,
            )
        case .invertColors:
            let raw = sections[Section.invertColors]
            if isNullSetting(raw) {
                return try AccessibilitySettingState(key: key, value: "off", supported: true)
            }
            guard let enabled = numericSetting(raw) else {
                return try unreadableState(
                    key,
                    nativeSetting: "accessibility_display_inversion_enabled",
                )
            }
            return try AccessibilitySettingState(
                key: key,
                value: enabled == 1 ? "on" : "off",
                supported: true,
            )
        case .boldText:
            let raw = sections[Section.boldText]
            if isNullSetting(raw), let sdk = numericSetting(sections[Section.sdkLevel]), sdk >= 31 {
                return try AccessibilitySettingState(key: key, value: "off", supported: true)
            }
            guard let adjustment = numericSetting(raw) else {
                return try unreadableState(key, nativeSetting: "font_weight_adjustment")
            }
            let value = adjustment > 0 ? "on" : "off"
            return try AccessibilitySettingState(key: key, value: value, supported: true)
        case .increaseContrast:
            let value =
                sections[Section.increaseContrast]?.trimmingCharacters(
                    in: .whitespacesAndNewlines,
                ) == "1" ? "on" : "off"
            return try AccessibilitySettingState(key: key, value: value, supported: true)
        case .reduceMotion:
            let values = [
                sections[Section.windowAnimation],
                sections[Section.transitionAnimation],
                sections[Section.animatorDuration],
            ]
            // An unset scale is the Android default, 1.0 (a fresh AVD often has only some set).
            let scales = values.map { isNullSetting($0) ? 1.0 : numericSetting($0) }
            guard scales.allSatisfy({ $0 != nil }) else {
                return try unreadableState(key, nativeSetting: "animation_scales")
            }
            let value = scales.allSatisfy { $0 == 0 } ? "on" : "off"
            return try AccessibilitySettingState(key: key, value: value, supported: true)
        case .reduceTransparency, .buttonShapes:
            preconditionFailure("Settings Android lacks are never read")
        case .colorFilter:
            let enabled = sections[Section.daltonizerEnabled]?.trimmingCharacters(
                in: .whitespacesAndNewlines,
            )
            if enabled != "1" {
                return try AccessibilitySettingState(key: key, value: "none", supported: true)
            }
            guard
                let code = sections[Section.daltonizer]?.trimmingCharacters(
                    in: .whitespacesAndNewlines,
                ), let value = colorFilterByDaltonizerCode[code]
            else { return try unreadableState(key, nativeSetting: "display_daltonizer") }
            return try AccessibilitySettingState(key: key, value: value, supported: true)
        }
    }

    static func effectiveAppearance(_ output: String?) -> String? {
        guard let output else { return nil }
        let lines = output.lowercased().split(separator: "\n").map(String.init)
        let effectiveCandidates = lines.filter {
            $0.contains("computed") || $0.contains("effective") || !$0.contains("auto")
        }
        for line in effectiveCandidates.reversed() {
            if line.range(of: #"\byes\b"#, options: .regularExpression) != nil {
                return "dark"
            }
            if line.range(of: #"\bno\b"#, options: .regularExpression) != nil {
                return "light"
            }
        }
        return nil
    }

    static func unreadableState(
        _ key: AccessibilitySettingKey,
        nativeSetting: String,
    ) throws -> AccessibilitySettingState {
        try AccessibilitySettingState(
            key: key,
            supported: false,
            reason: "Android setting \(nativeSetting) returned an unreadable value.",
        )
    }

    static func isNullSetting(_ value: String?) -> Bool {
        guard let value else { return true }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty || normalized == "null"
    }

    static func numericSetting(_ value: String?) -> Double? {
        guard !isNullSetting(value), let value else { return nil }
        return Double(value.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func normalizedBootIdentity(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? nil : normalized
    }
}
