import Foundation
import TrailRuntime

/// The element type the physical device's accessibility service reports for a node, with the raw
/// values of the public `XCUIElementType` enum (0 any ... 82 statusItem). Pure: no XCTest here.
public enum IOSAutomationElementType: Int, Sendable, CaseIterable {
    case any = 0
    case other = 1
    case application = 2
    case group = 3
    case window = 4
    case sheet = 5
    case drawer = 6
    case alert = 7
    case dialog = 8
    case button = 9
    case radioButton = 10
    case radioGroup = 11
    case checkBox = 12
    case disclosureTriangle = 13
    case popUpButton = 14
    case comboBox = 15
    case menuButton = 16
    case toolbarButton = 17
    case popover = 18
    case keyboard = 19
    case key = 20
    case navigationBar = 21
    case tabBar = 22
    case tabGroup = 23
    case toolbar = 24
    case statusBar = 25
    case table = 26
    case tableRow = 27
    case tableColumn = 28
    case outline = 29
    case outlineRow = 30
    case browser = 31
    case collectionView = 32
    case slider = 33
    case pageIndicator = 34
    case progressIndicator = 35
    case activityIndicator = 36
    case segmentedControl = 37
    case picker = 38
    case pickerWheel = 39
    case `switch` = 40
    case toggle = 41
    case link = 42
    case image = 43
    case icon = 44
    case searchField = 45
    case scrollView = 46
    case scrollBar = 47
    case staticText = 48
    case textField = 49
    case secureTextField = 50
    case datePicker = 51
    case textView = 52
    case menu = 53
    case menuItem = 54
    case menuBar = 55
    case menuBarItem = 56
    case map = 57
    case webView = 58
    case incrementArrow = 59
    case decrementArrow = 60
    case timeline = 61
    case ratingIndicator = 62
    case valueIndicator = 63
    case splitGroup = 64
    case splitter = 65
    case relevanceIndicator = 66
    case colorWell = 67
    case helpTag = 68
    case matte = 69
    case dockItem = 70
    case ruler = 71
    case rulerMarker = 72
    case grid = 73
    case levelIndicator = 74
    case cell = 75
    case layoutArea = 76
    case layoutItem = 77
    case handle = 78
    case stepper = 79
    case tab = 80
    case touchBar = 81
    case statusItem = 82

    /// Trail's canonical role for the type, the same decisions the simulator takes from its AX role
    /// strings (`IOSAccessibilityRoles`). A type with no counterpart there is `.other`; trait
    /// overrides come from `IOSAccessibilityRoles.applyingTraits`.
    public var canonicalRole: PerceptionRole {
        switch self {
        case .application: return .application
        case .window: return .window
        case .button: return .button
        case .popUpButton, .comboBox, .picker, .datePicker, .pickerWheel: return .picker
        case .checkBox, .`switch`, .toggle: return .`switch`
        case .radioButton, .tab: return .tab
        case .tabBar, .tabGroup: return .tabBar
        case .keyboard: return .keyboard
        case .key: return .key
        case .slider: return .slider
        case .link: return .link
        case .image: return .image
        case .searchField: return .searchField
        case .scrollView: return .scrollView
        case .staticText: return .text
        case .textField: return .textField
        case .secureTextField: return .secureTextField
        case .textView: return .textArea
        case .table, .outline, .collectionView: return .list
        case .tableRow, .outlineRow, .cell: return .listItem
        case .progressIndicator, .activityIndicator: return .progressIndicator
        case .menu: return .menu
        case .menuItem: return .menuItem
        default: return .other
        }
    }

    /// The role for a raw value as reported on the wire; unknown values are `.other`.
    public static func canonicalRole(forRawValue rawValue: Int) -> PerceptionRole {
        IOSAutomationElementType(rawValue: rawValue)?.canonicalRole ?? .other
    }
}
