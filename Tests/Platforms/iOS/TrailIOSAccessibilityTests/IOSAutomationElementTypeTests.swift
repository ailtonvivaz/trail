import Testing
import TrailRuntime

@testable import TrailIOSAccessibility

@Suite("Automation element type")
struct IOSAutomationElementTypeTests {
    @Test("Raw values are the public XCUIElementType values")
    func rawValues() {
        let table: [(IOSAutomationElementType, Int)] = [
            (.any, 0), (.other, 1), (.application, 2), (.group, 3), (.window, 4), (.button, 9),
            (.keyboard, 19), (.key, 20), (.tabBar, 22), (.table, 26), (.slider, 33),
            (.progressIndicator, 35), (.picker, 38), (.`switch`, 40), (.link, 42), (.image, 43),
            (.searchField, 45), (.scrollView, 46), (.staticText, 48), (.textField, 49),
            (.secureTextField, 50), (.textView, 52), (.menu, 53), (.menuItem, 54),
            (.webView, 58), (.cell, 75), (.stepper, 79), (.tab, 80), (.statusItem, 82),
        ]
        for (type, raw) in table {
            #expect(type.rawValue == raw, "\(type)")
            #expect(IOSAutomationElementType(rawValue: raw) == type)
        }
        #expect(IOSAutomationElementType.allCases.count == 83)
        #expect(IOSAutomationElementType.allCases.map(\.rawValue) == Array(0 ... 82))
    }

    @Test("Canonical roles follow the simulator's decisions")
    func canonicalRoles() {
        let table: [(IOSAutomationElementType, PerceptionRole)] = [
            (.application, .application), (.window, .window), (.button, .button),
            (.staticText, .text), (.textField, .textField), (.secureTextField, .secureTextField),
            (.textView, .textArea), (.searchField, .searchField), (.`switch`, .`switch`),
            (.checkBox, .`switch`), (.slider, .slider), (.link, .link), (.image, .image),
            (.table, .list), (.collectionView, .list), (.cell, .listItem),
            (.scrollView, .scrollView), (.tabBar, .tabBar), (.tab, .tab),
            (.picker, .picker), (.progressIndicator, .progressIndicator),
            (.activityIndicator, .progressIndicator), (.menu, .menu), (.menuItem, .menuItem),
            (.keyboard, .keyboard), (.key, .key),
            (.other, .other), (.group, .other), (.any, .other), (.webView, .other),
        ]
        for (type, role) in table {
            #expect(type.canonicalRole == role, "\(type)")
        }
        #expect(IOSAutomationElementType.canonicalRole(forRawValue: 999) == .other)
    }
}
