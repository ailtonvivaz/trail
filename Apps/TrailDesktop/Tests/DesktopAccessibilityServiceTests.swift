import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop Accessibility Service")
struct DesktopAccessibilityServiceTests {
    @Test(
        "Node mapping preserves raw traits, names measured bits, and redacts secure values"
    )
    func mapsTraitsWithoutInventingSemantics() throws {
        let raw = (UInt64(1) << 0) | (UInt64(1) << 53) | (UInt64(1) << 63)
        let source = AccessibilityNode(
            index: 7,
            depth: 1,
            role: "Button",
            label: "Continue",
            value: "secret",
            traitsRaw: raw,
            secure: true
        )

        let node = TrailDesktopService.accessibilityNode(source)
        let traits = try #require(node.iOSTraits)

        #expect(node.traitsRaw == raw)
        #expect(node.value == nil)
        #expect(traits.rawValue == raw)
        #expect(traits.setBits == [0, 53, 63])
        #expect(traits.items.map(\.name) == ["button", "toggleButton", nil])
        #expect(traits.unknownMask == UInt64(1) << 63)
    }

    @Test("Canonical tree flattens to pre-order rows: points from the viewport, nil for unobserved traits")
    func flattensCanonicalTree() throws {
        let geometry = try JSONDecoder().decode(ScreenGeometry.self, from: Data("""
        {"viewportInScreenPoints":{"x":0,"y":0,"width":400,"height":800},"scale":2,"orientation":"portrait"}
        """.utf8))
        let result = AccessibilityTreeResult(
            deviceID: "ios-simulator:device",
            sessionID: "s",
            generation: 1,
            schemaVersion: 1,
            platform: "ios",
            applicationID: "com.trail.sample",
            detail: .full,
            screen: AccessibilityScreenSize(width: 400, height: 800),
            observedTraits: ["heading", "checkable", "checked", "selected", "disabled", "secure"],
            elementCount: 2,
            collapsedElements: nil,
            filter: nil,
            truncation: nil,
            geometry: geometry,
            elements: [
                AccessibilityTreeElement(
                    id: "e0",
                    role: .application,
                    label: "Sample",
                    nativeRole: "AXApplication",
                    children: [
                        AccessibilityTreeElement(
                            id: "e4",
                            role: .switch,
                            label: "Wi-Fi",
                            frame: AccessibilityNormalizedFrame(x: 0.1, y: 0.25, width: 0.5, height: 0.05),
                            traits: ["checkable", "checked", "button"],
                            readingOrder: 1,
                            nativeRole: "AXCheckBox/AXSwitch"
                        ),
                    ]
                ),
            ],
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "c")
        )

        let rows = TrailDesktopService.accessibilityNodes(result, geometry: geometry)

        #expect(rows.map(\.index) == [0, 4])
        #expect(rows[1].parentIndex == 0)
        #expect(rows[1].depth == 1)
        #expect(rows[1].role == "AXCheckBox")
        #expect(rows.map(\.canonicalRole) == [.application, .switch])
        #expect(rows[1].subrole == "AXSwitch")
        #expect(rows[1].frame == CGRect(x: 40, y: 200, width: 200, height: 40))
        #expect(rows[1].checkable == true)
        #expect(rows[1].checked == true)
        #expect(rows[1].heading == false)
        #expect(rows[1].focused == nil)
        #expect(rows[1].enabled == true)
        #expect(rows[1].traitsRaw == (UInt64(1) << 0) | (UInt64(1) << 53))
    }

    @Test("Node mapping carries heading/checkable/checked and search finds positive observations")
    func mapsSemanticFlags() {
        let heading = TrailDesktopService.accessibilityNode(
            AccessibilityNode(index: 1, depth: 0, label: "Title", secure: false, heading: true)
        )
        let toggle = TrailDesktopService.accessibilityNode(
            AccessibilityNode(
                index: 2, depth: 0, label: "Subscribe", secure: false, checkable: true, checked: false
            )
        )
        let unobserved = TrailDesktopService.accessibilityNode(
            AccessibilityNode(index: 3, depth: 0, label: "Body", secure: false)
        )

        #expect(heading.heading == true)
        #expect(heading.checkable == nil)
        #expect(toggle.checkable == true)
        #expect(toggle.checked == false)
        #expect(unobserved.heading == nil && unobserved.checkable == nil && unobserved.checked == nil)
        #expect(heading.matches(query: "heading"))
        #expect(toggle.matches(query: "unchecked"))
        #expect(!unobserved.matches(query: "heading"))
    }

    @Test("Node search projects known names, bit indexes, raw mask, and observed metadata")
    func searchesTraitProjectionAndObservedMetadata() {
        let raw = (UInt64(1) << 6) | (UInt64(1) << 24) | (UInt64(1) << 42)
        let node = DesktopAccessibilityNode(
            index: 1,
            parentIndex: nil,
            depth: 0,
            role: "Other",
            subrole: nil,
            label: nil,
            identifier: nil,
            value: "Visible value",
            help: "Checkout help",
            placeholder: "Passenger name",
            roleDescription: "Travel field",
            frame: nil,
            enabled: true,
            focused: false,
            selected: false,
            traitsRaw: raw,
            secure: false
        )

        #expect(node.matches(query: "static text"))
        #expect(node.matches(query: "secureTextField"))
        #expect(node.matches(query: "bit:42"))
        #expect(node.matches(query: String(raw)))
        #expect(node.matches(query: "checkout passenger travel"))
        #expect(!node.matches(query: "toggle"))
    }

    @Test("Settings mapping preserves provider notes as optional metadata")
    func mapsSettingNotes() throws {
        let result = AccessibilitySettingsResult(
            deviceID: "android:pixel",
            sessionID: "session-one",
            generation: 4,
            mode: .full,
            catalog: [
                AccessibilitySettingDescriptor(
                    key: .reduceMotion,
                    kind: .toggle,
                    acceptedValues: ["on", "off"],
                    note: "Open applications may require relaunch."
                ),
            ],
            settings: [
                AccessibilitySettingState(
                    key: .reduceMotion,
                    value: "off",
                    supported: true
                ),
            ],
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "test")
        )

        let mapped = TrailDesktopService.accessibilitySettings(result)
        let descriptor = try #require(mapped.descriptor(for: .reduceMotion))

        #expect(descriptor.note == "Open applications may require relaunch.")
    }

    @Test("An Android catalog maps its own keys and raw steps; iOS-only keys stay absent")
    func mapsPlatformCatalog() throws {
        let result = AccessibilitySettingsResult(
            deviceID: "android:pixel",
            sessionID: "session-one",
            generation: 4,
            mode: .full,
            catalog: [
                AccessibilitySettingDescriptor(
                    key: .textSize,
                    kind: .choice,
                    acceptedValues: ["0.85x", "1x", "1.6x", "2x"]
                ),
                AccessibilitySettingDescriptor(
                    key: .displaySize,
                    kind: .choice,
                    acceptedValues: ["356", "420", "460"]
                ),
                AccessibilitySettingDescriptor(
                    key: .invertColors,
                    kind: .toggle,
                    acceptedValues: ["on", "off"]
                ),
            ],
            settings: [
                AccessibilitySettingState(key: .textSize, value: "1.6x", supported: true),
                AccessibilitySettingState(key: .displaySize, value: "420", supported: true),
                AccessibilitySettingState(key: .invertColors, value: "on", supported: true),
            ],
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "test")
        )

        let mapped = TrailDesktopService.accessibilitySettings(result)

        #expect(mapped.catalog.map(\.key) == [.textSize, .displaySize, .invertColors])
        #expect(mapped.descriptor(for: .reduceTransparency) == nil)
        #expect(mapped.descriptor(for: .buttonShapes) == nil)
        #expect(mapped.state(for: .textSize)?.value == "1.6x")
        #expect(mapped.descriptor(for: .displaySize)?.acceptedValues == ["356", "420", "460"])
    }

    @Test("Every accessibility setting key has a distinct localized title")
    func settingTitles() {
        let keys = DesktopAccessibilitySettingKey.allCases.map(\.localizedTitle.key)
        #expect(Set(keys).count == DesktopAccessibilitySettingKey.allCases.count)
        #expect(keys.contains("accessibility.setting.display_size"))
        #expect(keys.contains("accessibility.setting.invert_colors"))
    }
}
