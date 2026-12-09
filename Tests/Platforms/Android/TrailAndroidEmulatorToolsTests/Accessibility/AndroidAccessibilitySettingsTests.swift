import Testing
import TrailAndroidShared
import TrailRuntime
import TrailTools

@testable import TrailAndroidToolsShared

struct AndroidAccessibilitySettingsTests {
    private let bootIdentity = "11111111-2222-3333-4444-555555555555"

    @Test("Full read batches Android settings, maps semantics, and omits iOS-only keys")
    func fullRead() async throws {
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(
                output: batchOutput(
                    [
                        ("boot.before", bootIdentity),
                        ("appearance", "Night mode: auto\nNight mode last computed: yes"),
                        ("text-size", "1.15000004"),
                        ("bold-text", "300"),
                        ("display-density", "Physical density: 420\nOverride density: 460"),
                        ("display-physical-size", "Physical size: 1080x2400"),
                        ("increase-contrast", "1"),
                        ("window-animation-scale", "0.0"),
                        ("transition-animation-scale", "0"),
                        ("animator-duration-scale", "0.00"),
                        ("invert-colors", "1"),
                        ("daltonizer-enabled", "1"),
                        ("daltonizer", "12"),
                        ("boot.after", bootIdentity),
                    ], preamble: "adb preamble that is not a section",
                )),
        ])
        let controller = makeController(executor: executor)

        let payload = try await controller.read(mode: .full)

        #expect(payload.mode == .full)
        #expect(payload.catalog.map(\.key) == AndroidAccessibilitySettingsController.platformKeys)
        #expect(payload.settings.map(\.key) == AndroidAccessibilitySettingsController.platformKeys)
        let catalog = Dictionary(uniqueKeysWithValues: payload.catalog.map { ($0.key, $0) })
        #expect(
            try #require(catalog[.textSize]).acceptedValues
                == ["0.85x", "1x", "1.15x", "1.3x", "1.5x", "1.8x", "2x"],
        )
        #expect(
            try #require(catalog[.displaySize]).acceptedValues
                == ["356", "420", "460", "500", "540"],
        )
        let states = Dictionary(uniqueKeysWithValues: payload.settings.map { ($0.key, $0) })
        #expect(try #require(states[.appearance]).value == "dark")
        #expect(try #require(states[.textSize]).value == "1.15x")
        #expect(try #require(states[.displaySize]).value == "460")
        #expect(try #require(states[.invertColors]).value == "on")
        #expect(try #require(states[.boldText]).value == "on")
        #expect(try #require(states[.increaseContrast]).value == "on")
        #expect(try #require(states[.reduceMotion]).value == "on")
        #expect(try #require(states[.colorFilter]).value == "deuteranopia")
        #expect(states[.reduceTransparency] == nil)
        #expect(states[.buttonShapes] == nil)

        let commands = await executor.commands()
        let command = try #require(commands.first)
        #expect(commands.count == 1)
        #expect(command.executable == "/sdk/platform-tools/adb")
        #expect(Array(command.arguments.prefix(3)) == ["-s", "emulator-5554", "shell"])
        #expect(command.arguments.count == 4)
        let script = command.arguments[3]
        #expect(script.contains("cmd uimode night"))
        #expect(script.contains("settings get global window_animation_scale"))
        #expect(script.contains("wm density"))
        #expect(script.contains("wm size"))
        #expect(script.contains("accessibility_display_inversion_enabled"))
        #expect(script.contains("/proc/sys/kernel/random/boot_id"))
        #expect(script.contains(bootIdentity))
    }

    @Test("Fast read only probes fast keys and resolves auto appearance to its effective mode")
    func fastRead() async throws {
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(
                output: batchOutput([
                    ("boot.before", bootIdentity),
                    ("appearance", "Night mode: auto\nNight mode last computed: no"),
                    ("text-size", "1.6"),
                    ("display-density", "Physical density: 420"),
                    ("display-physical-size", "Physical size: 1080x2400"),
                    ("increase-contrast", "0"),
                    ("boot.after", bootIdentity),
                ])),
        ])
        let controller = makeController(executor: executor)

        let payload = try await controller.read(mode: .fast)

        #expect(payload.settings.map(\.key) == [.appearance, .textSize, .increaseContrast])
        #expect(payload.settings.map(\.value) == ["light", "1.6x", "off"])
        // A ratio between steps is the current value, kept in order among the steps.
        #expect(
            payload.catalog.first { $0.key == .textSize }?.acceptedValues
                == ["0.85x", "1x", "1.15x", "1.3x", "1.5x", "1.6x", "1.8x", "2x"],
        )
        #expect(
            payload.catalog.first { $0.key == .displaySize }?.acceptedValues
                == ["356", "420", "460", "500", "540"],
        )
        let script = try #require(await executor.commands().first).arguments[3]
        #expect(script.contains("font_scale"))
        #expect(script.contains("high_text_contrast_enabled"))
        #expect(script.contains("font_weight_adjustment") == false)
        #expect(script.contains("animator_duration_scale") == false)
    }

    @Test("Fresh AVD null font_scale is the Android default 1x")
    func freshAVDTextSizeDefault() async throws {
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(output: settingOutput(section: "text-size", value: "null")),
        ])

        let state = try await makeController(executor: executor).readSetting(.textSize)

        #expect(state.supported)
        #expect(state.value == "1x")
    }

    @Test("An unset font_weight_adjustment on Android 12+ reads as bold text off")
    func unsetBoldTextIsOff() async throws {
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(output: batchOutput([
                ("boot.before", bootIdentity),
                ("bold-text", "null"),
                ("sdk-level", "36"),
                ("boot.after", bootIdentity),
            ])),
        ])

        let state = try await makeController(executor: executor).readSetting(.boldText)

        #expect(state.supported)
        #expect(state.value == "off")
    }

    @Test("Before Android 12 a missing font_weight_adjustment does not claim bold-text support")
    func unavailableBoldText() async throws {
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(output: batchOutput([
                ("boot.before", bootIdentity),
                ("bold-text", "null"),
                ("sdk-level", "30"),
                ("boot.after", bootIdentity),
            ])),
        ])

        let state = try await makeController(executor: executor).readSetting(.boldText)

        #expect(state.supported == false)
        #expect(state.value == nil)
        #expect(state.reason?.contains("font_weight_adjustment") == true)
    }

    @Test("Unavailable font_weight_adjustment refuses mutation after the capability probe")
    func unavailableBoldTextMutation() async {
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(output: settingOutput(section: "bold-text", value: "null")),
        ])

        do {
            _ = try await makeController(executor: executor).apply(key: .boldText, value: "on")
            Issue.record("An unavailable native setting should not be mutated")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(await executor.commands().count == 1)
    }

    @Test("Animation defaults are off, while partially unreadable scales stay unsupported")
    func animationDefaultAndPartialFailure() async throws {
        let defaultExecutor = AccessibilitySettingsExecutor(results: [
            commandResult(
                output: batchOutput([
                    ("boot.before", bootIdentity),
                    ("window-animation-scale", "null"),
                    ("transition-animation-scale", "null"),
                    ("animator-duration-scale", "null"),
                    ("boot.after", bootIdentity),
                ])),
        ])
        let partialExecutor = AccessibilitySettingsExecutor(results: [
            commandResult(
                output: batchOutput([
                    ("boot.before", bootIdentity),
                    ("window-animation-scale", "1"),
                    ("transition-animation-scale", "malformed"),
                    ("animator-duration-scale", "1"),
                    ("boot.after", bootIdentity),
                ])),
        ])

        let mixedExecutor = AccessibilitySettingsExecutor(results: [
            commandResult(output: animationOutput(window: "1.0", transition: "1.0", animator: "null")),
        ])
        let mixedState = try await makeController(executor: mixedExecutor)
            .readSetting(.reduceMotion)
        #expect(mixedState.supported)
        #expect(mixedState.value == "off")

        let defaultState = try await makeController(executor: defaultExecutor)
            .readSetting(.reduceMotion)
        let partialState = try await makeController(executor: partialExecutor)
            .readSetting(.reduceMotion)

        #expect(defaultState.supported)
        #expect(defaultState.value == "off")
        #expect(partialState.supported == false)
        #expect(partialState.reason?.contains("animation_scales") == true)
    }

    @Test(
        "Android font scales are reported raw, snapping only float noise onto a step",
        arguments: [
            FontScaleCase(raw: "0.85", expected: "0.85x"),
            FontScaleCase(raw: "1.0", expected: "1x"),
            FontScaleCase(raw: "1.15000004", expected: "1.15x"),
            FontScaleCase(raw: "1.30", expected: "1.3x"),
            FontScaleCase(raw: "1.6", expected: "1.6x"),
            FontScaleCase(raw: "1.075", expected: "1.075x"),
            FontScaleCase(raw: "2.0", expected: "2x"),
            FontScaleCase(raw: "null", expected: "1x"),
        ],
    )
    func fontScaleQuantization(testCase: FontScaleCase) {
        #expect(AndroidAccessibilitySettingsController.textSize(for: testCase.raw) == testCase.expected)
    }

    @Test(
        "Each supported semantic setting maps to the established Android command",
        arguments: [
            MutationCommandCase(
                key: .appearance,
                value: "dark",
                command: "cmd uimode night yes",
            ),
            MutationCommandCase(
                key: .textSize,
                value: "2x",
                command: "settings put system font_scale 2",
            ),
            MutationCommandCase(
                key: .textSize,
                value: "1.15x",
                command: "settings put system font_scale 1.15",
            ),
            MutationCommandCase(
                key: .displaySize,
                value: "460",
                command: "wm density 460",
            ),
            MutationCommandCase(
                key: .displaySize,
                value: "420",
                command: "wm density reset",
            ),
            MutationCommandCase(
                key: .invertColors,
                value: "on",
                command: "settings put secure accessibility_display_inversion_enabled 1",
            ),
            MutationCommandCase(
                key: .boldText,
                value: "on",
                command: "settings put secure font_weight_adjustment 300",
            ),
            MutationCommandCase(
                key: .increaseContrast,
                value: "off",
                command: "settings put secure high_text_contrast_enabled 0",
            ),
            MutationCommandCase(
                key: .reduceMotion,
                value: "on",
                command: "settings put global window_animation_scale 0"
                    + " && settings put global transition_animation_scale 0"
                    + " && settings put global animator_duration_scale 0",
            ),
            MutationCommandCase(
                key: .colorFilter,
                value: "tritanopia",
                command: "settings put secure accessibility_display_daltonizer 13"
                    + " && settings put secure accessibility_display_daltonizer_enabled 1",
            ),
            MutationCommandCase(
                key: .colorFilter,
                value: "none",
                command: "settings put secure accessibility_display_daltonizer_enabled 0",
            ),
        ],
    )
    func mutationCommands(testCase: MutationCommandCase) throws {
        #expect(
            try AndroidAccessibilitySettingsController.mutationCommand(
                for: testCase.key,
                value: testCase.value,
                physicalDensity: 420,
            ) == testCase.command,
        )
    }

    @Test("Apply fences the mutation and confirms the requested semantic value")
    func applyAndConfirm() async throws {
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(output: appearanceOutput("Night mode: no")),
            commandResult(output: mutationOutput(postBootIdentity: bootIdentity)),
            commandResult(output: appearanceOutput("Night mode: yes")),
        ])
        let controller = makeController(executor: executor)

        let mutation = try await controller.setAndConfirm(key: .appearance, value: "dark")

        #expect(mutation.previous.value == "light")
        #expect(mutation.current.value == "dark")
        let commands = await executor.commands()
        #expect(commands.count == 3)
        let mutationScript = commands[1].arguments[3]
        #expect(mutationScript.contains("cmd uimode night yes"))
        #expect(mutationScript.contains("mutation.begin"))
        #expect(mutationScript.contains("mutation.status"))
        #expect(mutationScript.contains("boot.before"))
        #expect(mutationScript.contains("boot.after"))
    }

    @Test("Apply and restore preserve an unset native font scale")
    func restoresUnsetFontScale() async throws {
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(output: textSizeOutput("null")),
            commandResult(output: mutationOutput(postBootIdentity: bootIdentity)),
            commandResult(output: textSizeOutput("1.15")),
            commandResult(output: textSizeOutput("1.15")),
            commandResult(output: mutationOutput(postBootIdentity: bootIdentity)),
            commandResult(output: textSizeOutput("null")),
        ])
        let controller = makeController(executor: executor)

        let snapshot = try await controller.captureNativeSetting(.textSize)
        let mutation = try await controller.setAndConfirm(
            key: .textSize,
            value: "1.15x",
            previousSnapshot: snapshot,
        )
        let restored = try await controller.restoreNativeSetting(snapshot)

        #expect(mutation.previous.value == "1x")
        #expect(mutation.current.value == "1.15x")
        #expect(restored.value == "1x")
        let scripts = await executor.commands().map { $0.arguments[3] }
        #expect(scripts[1].contains("settings put system font_scale 1.15"))
        #expect(scripts[4].contains("settings delete system font_scale"))
    }

    @Test("Apply and restore preserve native automatic appearance")
    func restoresAutomaticAppearance() async throws {
        let automatic = "Night mode: auto\nNight mode last computed: no"
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(output: appearanceOutput(automatic)),
            commandResult(output: mutationOutput(postBootIdentity: bootIdentity)),
            commandResult(output: appearanceOutput("Night mode: yes")),
            commandResult(output: appearanceOutput("Night mode: yes")),
            commandResult(output: mutationOutput(postBootIdentity: bootIdentity)),
            commandResult(output: appearanceOutput(automatic)),
        ])
        let controller = makeController(executor: executor)

        let snapshot = try await controller.captureNativeSetting(.appearance)
        _ = try await controller.setAndConfirm(
            key: .appearance,
            value: "dark",
            previousSnapshot: snapshot,
        )
        let restored = try await controller.restoreNativeSetting(snapshot)

        #expect(restored.value == "light")
        let scripts = await executor.commands().map { $0.arguments[3] }
        #expect(scripts[4].contains("cmd uimode night auto"))
    }

    @Test("Apply and restore preserve custom native animation scales")
    func restoresCustomAnimationScales() async throws {
        let custom = animationOutput(window: "0.25", transition: "0.75", animator: "1.5")
        let disabled = animationOutput(window: "0", transition: "0", animator: "0")
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(output: custom),
            commandResult(output: mutationOutput(postBootIdentity: bootIdentity)),
            commandResult(output: disabled),
            commandResult(output: disabled),
            commandResult(output: mutationOutput(postBootIdentity: bootIdentity)),
            commandResult(output: custom),
        ])
        let controller = makeController(executor: executor)

        let snapshot = try await controller.captureNativeSetting(.reduceMotion)
        _ = try await controller.setAndConfirm(
            key: .reduceMotion,
            value: "on",
            previousSnapshot: snapshot,
        )
        let restored = try await controller.restoreNativeSetting(snapshot)

        #expect(restored.value == "off")
        let commands = await executor.commands()
        let restoreScript = try #require(commands.dropFirst(4).first).arguments[3]
        // The native values are quoted once for the inner restore command, then that complete
        // command is quoted again as the argument to `sh -c` by the fenced mutation script.
        #expect(restoreScript.contains(#"window_animation_scale '\''0.25'\''"#))
        #expect(restoreScript.contains(#"transition_animation_scale '\''0.75'\''"#))
        #expect(restoreScript.contains(#"animator_duration_scale '\''1.5'\''"#))
    }

    @Test("Session restore store preserves the first exact native snapshot")
    func restoreStorePreservesFirstNativeSnapshot() async throws {
        let automatic = "Night mode: auto\nNight mode last computed: no"
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(output: appearanceOutput(automatic)),
            commandResult(output: appearanceOutput("Night mode: yes")),
        ])
        let controller = makeController(executor: executor)
        let original = try await controller.captureNativeSetting(.appearance)
        let later = try await controller.captureNativeSetting(.appearance)
        let store = AndroidAccessibilitySettingsRestoreStore()
        let scope = try AndroidAccessibilitySettingsScope(
            deviceID: DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_API_36"),
            sessionID: "session-accessibility-restore",
            generation: 7,
        )

        await store.preserveIfAbsent(original, for: scope)
        await store.preserveIfAbsent(later, for: scope)

        #expect(await store.snapshot(for: .appearance, in: scope) == original)
        await store.remove(keys: [.appearance], from: scope)
        #expect(await store.snapshot(for: .appearance, in: scope) == nil)
    }

    @Test("Typed ADB timeout is preserved by accessibility settings")
    func preservesTypedTimeout() async {
        let controller = AndroidAccessibilitySettingsController(
            adbPath: "/sdk/platform-tools/adb",
            executor: AccessibilitySettingsFailingExecutor(
                error: TrailError(
                    code: .timeout,
                    message: "ADB settings probe timed out.",
                    retryable: true,
                ),
            ),
            commandTimeoutNanoseconds: 5_000_000_000,
            serial: "emulator-5554",
            expectedBootIdentity: bootIdentity,
        )

        do {
            _ = try await controller.read(mode: .fast)
            Issue.record("Expected the typed timeout to escape unchanged")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
            #expect(error.message == "ADB settings probe timed out.")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test(
        "Unsupported Android settings fail typed without issuing ADB commands",
        arguments: [
            AccessibilitySettingKey.reduceTransparency,
            AccessibilitySettingKey.buttonShapes,
        ],
    )
    func unsupportedMutation(key: AccessibilitySettingKey) async {
        let executor = AccessibilitySettingsExecutor(results: [])
        let controller = makeController(executor: executor)

        do {
            _ = try await controller.apply(key: key, value: "on")
            Issue.record("Unsupported setting mutation should fail")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.details.contains { $0.key == "setting" && $0.value == key.rawValue })
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(await executor.commands().isEmpty)
    }

    @Test("A pre-read boot mismatch fails as deviceChanged")
    func readBootMismatch() async {
        let otherBoot = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(
                termination: .exited(91),
                output: batchOutput([("boot.before", otherBoot)], includeEnd: false),
            ),
        ])
        let controller = makeController(executor: executor)

        do {
            _ = try await controller.read(mode: .fast)
            Issue.record("A stale boot fence should fail")
        } catch let error as TrailError {
            #expect(error.code == .deviceChanged)
            #expect(error.retryable)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("A post-mutation boot mismatch reports actionOutcomeUnknown and skips confirmation")
    func mutationBootMismatch() async {
        let otherBoot = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(output: appearanceOutput("Night mode: no")),
            commandResult(output: mutationOutput(postBootIdentity: otherBoot)),
        ])
        let controller = makeController(executor: executor)

        do {
            _ = try await controller.apply(key: .appearance, value: "dark")
            Issue.record("An unfenced mutation outcome should fail")
        } catch let error as TrailError {
            #expect(error.code == .actionOutcomeUnknown)
            #expect(error.retryable)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(await executor.commands().count == 2)
    }

    @Test("A mutation that does not confirm reports actionOutcomeUnknown")
    func confirmationMismatch() async {
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(output: appearanceOutput("Night mode: no")),
            commandResult(output: mutationOutput(postBootIdentity: bootIdentity)),
            commandResult(output: appearanceOutput("Night mode: no")),
        ])
        let controller = makeController(executor: executor)

        do {
            _ = try await controller.apply(key: .appearance, value: "dark")
            Issue.record("An unconfirmed mutation should fail")
        } catch let error as TrailError {
            #expect(error.code == .actionOutcomeUnknown)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test(
        "Display size steps follow Android Settings DisplayDensityUtils",
        arguments: [
            DensityCase(density: 420, minimumDimension: 1080, steps: [356, 420, 460, 500, 540]),
            DensityCase(density: 440, minimumDimension: 1080, steps: [374, 440, 490, 540]),
            DensityCase(density: 320, minimumDimension: 720, steps: [272, 320, 360]),
            DensityCase(density: 160, minimumDimension: 1600, steps: [136, 160, 186, 212, 240]),
        ],
    )
    func displayDensitySteps(testCase: DensityCase) {
        #expect(
            AndroidAccessibilitySettingsController.displayDensitySteps(
                defaultDensity: testCase.density,
                minimumDimensionPixels: testCase.minimumDimension,
            ) == testCase.steps,
        )
    }

    @Test("wm density and wm size parse physical, override, and the smaller side")
    func parsesWindowManagerOutput() {
        let plain = AndroidAccessibilitySettingsController.parseDisplayDensity(
            "Physical density: 420",
        )
        #expect(plain == AndroidDisplayDensity(physical: 420, override: nil))
        let overridden = AndroidAccessibilitySettingsController.parseDisplayDensity(
            "Physical density: 420\nOverride density: 333",
        )
        #expect(overridden?.effective == 333)
        #expect(AndroidAccessibilitySettingsController.parseDisplayDensity("garbage") == nil)
        #expect(
            AndroidAccessibilitySettingsController.parsePhysicalMinimumDimension(
                "Physical size: 1080x2400\nOverride size: 720x1600",
            ) == 1080,
        )
        // A custom override between steps is the current value, kept in order.
        #expect(
            AndroidAccessibilitySettingsController.displaySizes(
                density: overridden,
                minimumDimensionPixels: 1080,
            ) == ["333", "356", "420", "460", "500", "540"],
        )
    }

    @Test("Unreadable display density reports the setting unsupported with no steps")
    func unreadableDisplaySize() async throws {
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(
                output: batchOutput([
                    ("boot.before", bootIdentity),
                    ("display-density", "error"),
                    ("display-physical-size", "Physical size: 1080x2400"),
                    ("boot.after", bootIdentity),
                ]),
            ),
        ])

        let state = try await makeController(executor: executor).readSetting(.displaySize)

        #expect(state.supported == false)
        #expect(state.reason?.contains("wm density") == true)
    }

    @Test("Display size apply writes the override, confirms it, and restore resets it")
    func displaySizeApplyAndRestore() async throws {
        let physical = displayOutput(density: "Physical density: 420")
        let overridden = displayOutput(density: "Physical density: 420\nOverride density: 500")
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(output: physical),
            commandResult(output: mutationOutput(postBootIdentity: bootIdentity)),
            commandResult(output: overridden),
            commandResult(output: overridden),
            commandResult(output: mutationOutput(postBootIdentity: bootIdentity)),
            commandResult(output: physical),
        ])
        let controller = makeController(executor: executor)

        let snapshot = try await controller.captureNativeSetting(.displaySize)
        let mutation = try await controller.setAndConfirm(
            key: .displaySize,
            value: "500",
            previousSnapshot: snapshot,
        )
        let restored = try await controller.restoreNativeSetting(snapshot)

        #expect(mutation.previous.value == "420")
        #expect(mutation.current.value == "500")
        #expect(restored.value == "420")
        let scripts = await executor.commands().map { $0.arguments[3] }
        #expect(scripts[1].contains("wm density 500"))
        #expect(scripts[4].contains("wm density reset"))
    }

    @Test("A value outside the device's steps is refused before any mutation")
    func refusesValueOutsideSteps() async {
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(output: displayOutput(density: "Physical density: 420")),
        ])

        do {
            _ = try await makeController(executor: executor).apply(key: .displaySize, value: "480")
            Issue.record("A density Settings does not offer should be refused")
        } catch let error as TrailError {
            #expect(error.code == .invalidArgument)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(await executor.commands().count == 1)
    }

    @Test("Null color inversion is off and the toggle restores the unset value")
    func invertColorsDefaultAndRestore() async throws {
        let executor = AccessibilitySettingsExecutor(results: [
            commandResult(output: settingOutput(section: "invert-colors", value: "null")),
            commandResult(output: mutationOutput(postBootIdentity: bootIdentity)),
            commandResult(output: settingOutput(section: "invert-colors", value: "1")),
            commandResult(output: settingOutput(section: "invert-colors", value: "1")),
            commandResult(output: mutationOutput(postBootIdentity: bootIdentity)),
            commandResult(output: settingOutput(section: "invert-colors", value: "null")),
        ])
        let controller = makeController(executor: executor)

        let snapshot = try await controller.captureNativeSetting(.invertColors)
        let mutation = try await controller.setAndConfirm(
            key: .invertColors,
            value: "on",
            previousSnapshot: snapshot,
        )
        let restored = try await controller.restoreNativeSetting(snapshot)

        #expect(mutation.previous.value == "off")
        #expect(mutation.current.value == "on")
        #expect(restored.value == "off")
        let scripts = await executor.commands().map { $0.arguments[3] }
        #expect(scripts[4].contains("settings delete secure accessibility_display_inversion_enabled"))
    }

    private func displayOutput(density: String) -> String {
        batchOutput([
            ("boot.before", bootIdentity),
            ("display-density", density),
            ("display-physical-size", "Physical size: 1080x2400"),
            ("boot.after", bootIdentity),
        ])
    }

    private func makeController(
        executor: AccessibilitySettingsExecutor,
    ) -> AndroidAccessibilitySettingsController {
        AndroidAccessibilitySettingsController(
            adbPath: "/sdk/platform-tools/adb",
            executor: executor,
            commandTimeoutNanoseconds: 5_000_000_000,
            serial: "emulator-5554",
            expectedBootIdentity: bootIdentity,
        )
    }

    private func appearanceOutput(_ appearance: String) -> String {
        batchOutput([
            ("boot.before", bootIdentity),
            ("appearance", appearance),
            ("boot.after", bootIdentity),
        ])
    }

    private func mutationOutput(postBootIdentity: String) -> String {
        batchOutput([
            ("boot.before", bootIdentity),
            ("mutation.begin", ""),
            ("mutation.status", "0"),
            ("boot.after", postBootIdentity),
        ])
    }

    private func textSizeOutput(_ value: String) -> String {
        settingOutput(section: "text-size", value: value)
    }

    private func animationOutput(
        window: String,
        transition: String,
        animator: String,
    ) -> String {
        batchOutput([
            ("boot.before", bootIdentity),
            ("window-animation-scale", window),
            ("transition-animation-scale", transition),
            ("animator-duration-scale", animator),
            ("boot.after", bootIdentity),
        ])
    }

    private func settingOutput(section: String, value: String) -> String {
        batchOutput([
            ("boot.before", bootIdentity),
            (section, value),
            ("boot.after", bootIdentity),
        ])
    }
}

struct FontScaleCase: Sendable, CustomTestStringConvertible {
    let raw: String
    let expected: String

    var testDescription: String { "\(raw) -> \(expected)" }
}

struct DensityCase: Sendable, CustomTestStringConvertible {
    let density: Int
    let minimumDimension: Int
    let steps: [Int]

    var testDescription: String { "\(density)dpi min \(minimumDimension)px" }
}

struct MutationCommandCase: Sendable, CustomTestStringConvertible {
    let key: AccessibilitySettingKey
    let value: String
    let command: String

    var testDescription: String { "\(key.rawValue)=\(value)" }
}

private actor AccessibilitySettingsExecutor: AndroidCommandExecuting {
    private var queuedResults: [AndroidCommandResult]
    private var recordedCommands: [AndroidCommand] = []

    init(results: [AndroidCommandResult]) {
        queuedResults = results
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds _: UInt64,
    ) async throws -> AndroidCommandResult {
        recordedCommands.append(command)
        guard !queuedResults.isEmpty else {
            throw TrailError(code: .internal, message: "Unexpected Android settings test command.")
        }
        return queuedResults.removeFirst()
    }

    func commands() -> [AndroidCommand] {
        recordedCommands
    }
}

private struct AccessibilitySettingsFailingExecutor: AndroidCommandExecuting {
    let error: TrailError

    func run(
        _: AndroidCommand,
        timeoutNanoseconds _: UInt64,
    ) async throws -> AndroidCommandResult {
        throw error
    }
}

private func commandResult(
    termination: AndroidCommandTermination = .exited(0),
    output: String,
) -> AndroidCommandResult {
    AndroidCommandResult(
        termination: termination,
        standardOutput: output,
        standardError: "",
    )
}

private func batchOutput(
    _ sections: [(String, String)],
    preamble: String? = nil,
    includeEnd: Bool = true,
) -> String {
    let prefix = AndroidAccessibilitySettingsController.sectionMarkerPrefix
    var lines: [String] = []
    if let preamble { lines.append(preamble) }
    for (section, value) in sections {
        lines.append(prefix + section)
        lines.append(value)
    }
    if includeEnd { lines.append(prefix + "end") }
    return lines.joined(separator: "\n") + "\n"
}
