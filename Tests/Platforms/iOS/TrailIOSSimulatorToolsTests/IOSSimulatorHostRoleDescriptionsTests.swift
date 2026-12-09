import AppKit
import Testing
@testable import TrailIOSSimulatorTools

@Suite("Role descriptions the host makes up are dropped (B4)")
struct IOSSimulatorHostRoleDescriptionsTests {
    @Test("AppKit's default description for the element's role, in this process's language, is not the app's")
    func hostDefaultsAreDropped() throws {
        let button = try #require(NSAccessibility.Role.button.description(with: nil))
        #expect(IOSSimulatorHostRoleDescriptions.appOwn(button, role: "AXButton", subrole: nil) == nil)
        let tab = try #require(NSAccessibility.Role.radioButton.description(with: .tabButtonSubrole))
        #expect(IOSSimulatorHostRoleDescriptions.appOwn(tab, role: "AXRadioButton", subrole: "AXTabButton") == nil)
        #expect(IOSSimulatorHostRoleDescriptions.appOwn("", role: "AXButton", subrole: nil) == nil)
        #expect(IOSSimulatorHostRoleDescriptions.appOwn(nil, role: "AXButton", subrole: nil) == nil)
    }

    @Test("A description the app set stays, even when it is another role's default")
    func appDescriptionStays() throws {
        #expect(IOSSimulatorHostRoleDescriptions.appOwn("Coffee card", role: "AXGroup", subrole: nil) == "Coffee card")
        let link = try #require(NSAccessibility.Role.link.description(with: nil))
        #expect(IOSSimulatorHostRoleDescriptions.appOwn(link, role: "AXButton", subrole: nil) == link)
    }
}
