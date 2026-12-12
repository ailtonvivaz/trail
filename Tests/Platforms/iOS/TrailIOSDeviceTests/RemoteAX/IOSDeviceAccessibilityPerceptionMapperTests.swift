import CoreGraphics
import Foundation
import Testing
import TrailIOSAccessibility
import TrailRuntime

@testable import TrailIOSDevice

@Suite("IOSDeviceAccessibilityPerceptionMapper", .timeLimit(.minutes(1)))
struct IOSDeviceAccessibilityPerceptionMapperTests {
    // swiftlint:disable:next force_try
    private static let geometry = try! ScreenGeometry(
        viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 402, height: 874),
        pixelSize: ScreenPixelSize(width: 1206, height: 2622), scale: 3)

    private static func node(
        _ id: UInt64, parent: Int? = nil, depth: Int = 0, type: IOSAutomationElementType, label: String = "",
        value: String = "", identifier: String = "", frame: CGRect? = CGRect(x: 0, y: 0, width: 10, height: 10),
        traits: UInt64 = 0, enabled: Bool = true, focused: Bool = false, placeholder: String = ""
    ) -> IOSDeviceAXNode {
        IOSDeviceAXNode(
            object: AXPTranslationObject(pid: 10, objectID: id, isApplicationElement: false),
            parentIndex: parent, depth: depth, label: label, value: value, placeholder: placeholder,
            valueDescription: "", identifier: identifier, frame: frame, automationType: type.rawValue, role: 0,
            traits: traits, isElement: true, isEnabled: enabled, isSelected: false, isFocused: focused,
            isVisible: true, isRemote: false, remotePID: 0, childCount: 0)
    }

    private func observe(_ nodes: [IOSDeviceAXNode], truncation: IOSDeviceAXTruncation? = nil, owner: String? = nil)
        throws -> PlatformPerceptionObservation
    {
        try IOSDeviceAccessibilityPerceptionMapper.observation(
            IOSDeviceAXWalk(nodes: nodes, truncation: truncation, requests: nodes.count),
            applicationID: "com.example.app", geometry: Self.geometry, systemOwner: owner)
    }

    @Test("Roles come from the automation type, with the shared trait overrides")
    func roles() throws {
        let observation = try observe([
            Self.node(1, type: .application),
            Self.node(2, parent: 0, type: .button, label: "Pay", identifier: "pay"),
            Self.node(3, parent: 0, type: .button, label: "Terms", traits: 1 << 1),
            Self.node(4, parent: 0, type: .textField, label: "Name", focused: true, placeholder: "Your name"),
            Self.node(5, parent: 0, type: .staticText, label: "Hello"),
            Self.node(6, parent: 0, type: .other, traits: 1 << 9),
        ])
        #expect(observation.nodes.map(\.role) == [.application, .button, .link, .textField, .text, .progressIndicator])
        #expect(observation.nodes[1].accessibilityIdentifier == "pay")
        #expect(observation.nodes[3].focused == true)
        #expect(observation.nodes[1].focused == nil)
        #expect(observation.nodes[3].placeholder == "Your name")
        #expect(observation.nodes[1].parentIndex == 0)
    }

    @Test("A flat list whose elements carry the scrollable trait makes their parent the scrolling area")
    func scrollableTraitMarksTheArea() throws {
        let scrollable: UInt64 = 1 << 33
        let observation = try observe([
            Self.node(1, type: .application),
            Self.node(2, parent: 0, type: .other, label: "Ajustes"),
            Self.node(3, parent: 1, type: .button, label: "Wi-Fi", traits: scrollable),
            Self.node(4, parent: 1, type: .button, label: "Bluetooth", traits: scrollable),
            Self.node(5, parent: 0, type: .button, label: "Tab"),
        ])
        #expect(observation.nodes.map(\.scrollable) == [nil, true, nil, nil, nil])
    }

    @Test("A secure field never leaks its value")
    func secureValue() throws {
        let observation = try observe([
            Self.node(1, type: .application),
            Self.node(2, parent: 0, type: .secureTextField, label: "Password", value: "hunter2"),
            Self.node(3, parent: 0, type: .textField, label: "Pin", value: "1234", traits: 1 << 24),
        ])
        #expect(observation.nodes[1].value == nil)
        #expect(observation.nodes[2].value == nil)
        #expect(observation.nodes[2].role == .secureTextField)
    }

    @Test("Keyboard keys mark the keyboard visible; scroll containers are scrollable; headers are headings")
    func flags() throws {
        let plain = try observe([Self.node(1, type: .application), Self.node(2, parent: 0, type: .button)])
        #expect(plain.keyboardVisible == false)
        let withKeys = try observe([
            Self.node(1, type: .application), Self.node(2, parent: 0, type: .keyboard),
            Self.node(3, parent: 1, type: .key, label: "a"),
        ])
        #expect(withKeys.keyboardVisible == true)
        let scroll = try observe([
            Self.node(1, type: .application), Self.node(2, parent: 0, type: .table),
            Self.node(3, parent: 0, type: .staticText, label: "Title", traits: 1 << 16),
        ])
        #expect(scroll.nodes[1].scrollable == true)
        #expect(scroll.nodes[2].heading == true)
        #expect(scroll.nodes[0].scrollable == nil)
    }

    @Test("A system owner turns the root into a window that spans the screen")
    func systemWindow() throws {
        let observation = try observe(
            [Self.node(1, type: .application, frame: nil), Self.node(2, parent: 0, type: .button, label: "Allow")],
            owner: "com.apple.springboard")
        #expect(observation.nodes[0].role == .window)
        #expect(observation.nodes[0].systemOwner == "com.apple.springboard")
        #expect(observation.nodes[0].frameInScreenPoints == Self.geometry.viewportInScreenPoints)
        #expect(observation.nodes[1].systemOwner == nil)
    }

    @Test("Truncation and clipped text are reported")
    func truncation() throws {
        let long = String(repeating: "x", count: PerceptionLimits.maximumTextBytes + 50)
        let observation = try observe(
            [Self.node(1, type: .application), Self.node(2, parent: 0, type: .staticText, label: long)],
            truncation: .nodeLimit)
        #expect(observation.truncated)
        #expect(observation.truncationReason == "node_limit,text_limit")
        #expect(observation.nodes[1].label?.utf8.count == PerceptionLimits.maximumTextBytes)
    }

    @Test("An empty walk is retryable")
    func emptyWalk() {
        #expect(throws: TrailError.self) { try observe([]) }
    }

    @Test("Panel conversion follows the three orientation cases")
    func coordinates() {
        let upright = IOSDeviceAXCoordinates.panelPoint(fromUI: 0.25, 0.75, held: .portrait, uiIsLandscape: false)
        #expect(upright.x == 0.25 && upright.y == 0.75)
        let left = IOSDeviceAXCoordinates.panelPoint(fromUI: 0.25, 0.75, held: .landscapeLeft, uiIsLandscape: true)
        #expect(left.x == 0.25 && left.y == 0.25)
        let right = IOSDeviceAXCoordinates.panelPoint(fromUI: 0.25, 0.75, held: .landscapeRight, uiIsLandscape: true)
        #expect(right.x == 0.75 && right.y == 0.75)
        // A portrait-only app with the device on its side stays upright.
        let sideways = IOSDeviceAXCoordinates.panelPoint(fromUI: 0.25, 0.75, held: .landscapeLeft, uiIsLandscape: false)
        #expect(sideways.x == 0.25 && sideways.y == 0.75)
        // The inverse undoes it.
        let back = IOSDeviceAXCoordinates.uiPoint(fromPanel: left.x, left.y, held: .landscapeLeft, uiIsLandscape: true)
        #expect(back.x == 0.25 && back.y == 0.75)
    }
}
