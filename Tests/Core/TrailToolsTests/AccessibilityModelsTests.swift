import Foundation
import Testing
import TrailRuntime
@testable import TrailTools

struct AccessibilityModelsTests {
    @Test("Secure accessibility nodes cannot expose values")
    func secureNodeRedactsValue() throws {
        #expect(throws: TrailError.self) {
            _ = try AccessibilityNode(
                index: 0,
                depth: 0,
                role: "AXSecureTextField",
                value: "secret",
                secure: true
            )
        }
    }

    @Test("Accessibility hierarchy is bounded and pre-order")
    func hierarchyValidation() throws {
        #expect(throws: TrailError.self) {
            _ = try AccessibilityNode(index: 1, parentIndex: 1, depth: 1)
        }
        #expect(throws: TrailError.self) {
            _ = try AccessibilityNode(
                index: 0,
                depth: AccessibilityLimits.maximumDepth + 1
            )
        }
    }

    @Test("Only a checkable node carries a check state")
    func checkedRequiresCheckable() throws {
        #expect(throws: TrailError.self) {
            _ = try AccessibilityNode(index: 0, depth: 0, checked: true)
        }
        #expect(throws: TrailError.self) {
            _ = try AccessibilityNode(index: 0, depth: 0, checkable: false, checked: false)
        }
        let node = try AccessibilityNode(index: 0, depth: 0, checkable: true, checked: false)
        #expect(node.checked == false)
    }

    @Test("Unobserved semantic flags are omitted from JSON; observed ones are kept")
    func semanticFlagsEncoding() throws {
        let plain = try AccessibilityNode(index: 0, depth: 0, role: "AXStaticText", label: "Hi")
        let plainJSON = try #require(String(data: JSONEncoder().encode(plain), encoding: .utf8))
        #expect(!plainJSON.contains("heading"))
        #expect(!plainJSON.contains("checkable"))
        #expect(!plainJSON.contains("checked"))

        let observed = try AccessibilityNode(
            index: 0,
            depth: 0,
            role: "AXHeading",
            heading: true,
            checkable: false
        )
        let object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(observed)) as? [String: Any]
        )
        #expect(object["heading"] as? Bool == true)
        #expect(object["checkable"] as? Bool == false)
        #expect(object["checked"] == nil)
        let decoded = try JSONDecoder().decode(AccessibilityNode.self, from: JSONEncoder().encode(observed))
        #expect(decoded == observed)
    }

    @Test("iOS accessibility settings catalog is canonical and validates values")
    func settingsCatalog() throws {
        let catalog = AccessibilitySettingsCatalog.iOS
        #expect(AccessibilitySettingsCatalog.isCanonical(catalog.map(\.key)))
        #expect(catalog.contains { $0.key == .displaySize } == false)
        #expect(catalog.first { $0.key == .textSize }?.acceptedValues.first == "XS")
        try AccessibilitySettingsCatalog.validate(key: .textSize, value: "AX2", in: catalog)
        #expect(throws: TrailError.self) {
            try AccessibilitySettingsCatalog.validate(key: .reduceMotion, value: "maybe", in: catalog)
        }
        do {
            try AccessibilitySettingsCatalog.validate(key: .displaySize, value: "420", in: catalog)
            Issue.record("A setting outside the platform catalog should be refused")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
        }
    }

    @Test("A platform payload follows its own catalog in canonical order")
    func platformPayload() throws {
        let catalog = AccessibilitySettingsCatalog.iOS
        let fast = try AccessibilitySettingsPayload(
            mode: .fast,
            catalog: catalog,
            settings: [
                AccessibilitySettingState(key: .appearance, value: "dark", supported: true),
                AccessibilitySettingState(key: .textSize, value: "L", supported: true),
                AccessibilitySettingState(key: .increaseContrast, value: "off", supported: true),
            ]
        )
        #expect(fast.settings.count == 3)
        #expect(throws: TrailError.self) {
            _ = try AccessibilitySettingsPayload(
                mode: .fast,
                catalog: catalog,
                settings: [
                    AccessibilitySettingState(key: .appearance, value: "dark", supported: true),
                    AccessibilitySettingState(key: .textSize, value: "large", supported: true),
                    AccessibilitySettingState(key: .increaseContrast, value: "off", supported: true),
                ]
            )
        }
        #expect(AccessibilitySettingsCatalog.isCanonical([.textSize, .appearance]) == false)
        #expect(AccessibilitySettingsCatalog.isCanonical([.appearance, .appearance]) == false)
        #expect(AccessibilitySettingsCatalog.isCanonical([.appearance, .displaySize, .colorFilter]))
    }

    @Test("unsupported settings retain their reason")
    func unsupportedState() throws {
        let state = try AccessibilitySettingState(
            key: .boldText,
            supported: false,
            reason: "symbol unavailable"
        )
        #expect(state.value == nil)
        #expect(state.reason == "symbol unavailable")
    }
}
