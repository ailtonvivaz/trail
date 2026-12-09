import Foundation
import Testing
import TrailIOSDevice
import TrailRuntime
import TrailTools
@testable import TrailIOSDeviceTools

@Suite("Physical iOS device accessibility adjustments (2.3)")
struct IOSDeviceAccessibilityAdjustmentTests {
    private func states(_ payload: AccessibilitySettingsPayload) -> [AccessibilitySettingKey: AccessibilitySettingState] {
        Dictionary(uniqueKeysWithValues: payload.settings.map { ($0.key, $0) })
    }

    @Test("Every canonical text size round-trips through the camelCase wire name")
    func textSizesRoundTrip() throws {
        let expected = [
            "XS": "extraSmall", "S": "small", "M": "medium", "L": "large", "XL": "extraLarge",
            "XXL": "extraExtraLarge", "XXXL": "extraExtraExtraLarge", "AX1": "accessibilityMedium",
            "AX2": "accessibilityLarge", "AX3": "accessibilityExtraLarge",
            "AX4": "accessibilityExtraExtraLarge", "AX5": "accessibilityExtraExtraExtraLarge",
        ]
        #expect(Set(AccessibilitySettingsCatalog.iOSContentSizes) == Set(expected.keys))
        for (canonical, wire) in expected {
            let json = try #require(IOSDeviceAccessibilityMapper.wireJSON(for: .textSize, value: canonical))
            #expect(json == "\"\(wire)\"")
            #expect(IOSDeviceAccessibilityMapper.catalogValue(for: .textSize, wireJSON: json) == canonical)
        }
    }

    @Test("An unknown text size name is unsupported with ios_device_value_unrecognized")
    func unknownTextSize() async throws {
        var script = FakeIOSDeviceState.Script()
        script.settings = IOSDeviceConfigurationSnapshot(values: [.textSize: "\"extra-small\""])
        let payload = try await IOSDeviceToolsProvider.readAccessibilitySettings(
            mode: .full, connection: FakeIOSDeviceState(script)
        )
        let state = try #require(states(payload)[.textSize])
        #expect(state.supported == false)
        #expect(state.reason == "ios_device_value_unrecognized")
    }

    @Test("Increase Contrast is read by its action and set through the typed write, with the original in the ledger")
    func increaseContrastReadAndSet() async throws {
        var script = FakeIOSDeviceState.Script()
        script.increaseContrast = true
        let fake = FakeIOSDeviceState(script)
        let initial = try await IOSDeviceToolsProvider.readAccessibilitySettings(mode: .full, connection: fake)
        #expect(states(initial)[.increaseContrast]?.value == "on")
        #expect(fake.invocations == ["com.apple.coredevice.action.getdeviceincreasecontrast"])

        let guardrail = FakeChangeGuard()
        let payload = try await IOSDeviceToolsProvider.applyAccessibilitySetting(
            key: .increaseContrast, value: "off", connection: fake, changeGuard: guardrail
        )
        #expect(payload.previous.value == "on")
        #expect(payload.current.value == "off")
        #expect(fake.calls.contains(.applySetting(.increaseContrast, "false")))
        if case let .record(key, original)? = guardrail.events.last {
            #expect(key == .accessibility(.increaseContrast))
            let restore = try JSONDecoder().decode(IOSDeviceConfigurationRestore.self, from: original)
            #expect(restore == IOSDeviceConfigurationRestore(setting: .increaseContrast, valueJSON: "true"))
        } else {
            Issue.record("Expected the ledger record")
        }
    }

    @Test("A refused Increase Contrast getter makes it unsupported, never a wrong value")
    func increaseContrastGetterRefused() async throws {
        var script = FakeIOSDeviceState.Script()
        script.increaseContrast = nil
        let payload = try await IOSDeviceToolsProvider.readAccessibilitySettings(
            mode: .full, connection: FakeIOSDeviceState(script)
        )
        let state = try #require(states(payload)[.increaseContrast])
        #expect(state.supported == false)
        #expect(state.reason == "ios_device_setting_unreadable")
    }

    @Test("Button Shapes is Show Borders on the wire")
    func buttonShapesIsShowBorders() async throws {
        #expect(IOSDeviceAccessibilityMapper.setting(for: .buttonShapes) == .showBorders)
        let fake = FakeIOSDeviceState()
        let guardrail = FakeChangeGuard()
        let payload = try await IOSDeviceToolsProvider.applyAccessibilitySetting(
            key: .buttonShapes, value: "on", connection: fake, changeGuard: guardrail
        )
        #expect(payload.previous.value == "off")
        #expect(payload.current.value == "on")
        #expect(fake.calls.contains(.applySetting(.showBorders, "true")))
        if case let .record(key, original)? = guardrail.events.last {
            #expect(key == .accessibility(.showBorders))
            let restore = try JSONDecoder().decode(IOSDeviceConfigurationRestore.self, from: original)
            #expect(restore == IOSDeviceConfigurationRestore(setting: .showBorders, valueJSON: "false"))
        } else {
            Issue.record("Expected the ledger record")
        }
    }
}
