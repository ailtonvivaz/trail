import TrailClient

/// The icon of an element's role, for every list of elements. Only the role the app declared counts, in Trail's own
/// vocabulary, the same on iOS and Android: how the element looks on the screen never changes it.
extension AccessibilityElementRole {
    var symbol: String {
        switch self {
        case .application, .window: "trail.window"
        case .group: "trail.group"
        case .button: "trail.button"
        case .link: "trail.deep-links"
        case .text: "trail.text"
        case .textField, .searchField: "trail.text-field"
        case .image: "trail.image"
        case .switch: "trail.switch"
        case .checkbox: "trail.checkbox"
        case .radioButton: "trail.radio"
        case .slider: "trail.slider"
        case .picker: "trail.picker"
        case .progressIndicator: "trail.progress"
        case .list: "trail.list"
        case .cell: "trail.cell"
        case .tab, .tabBar: "trail.tab-bar"
        case .scrollView: "trail.scroll-area"
        case .webView: "globe"
        case .keyboard, .key: "trail.keyboard"
        case .other: "trail.unknown-element"
        }
    }
}

extension PerceptionRole {
    var symbol: String {
        switch self {
        case .application, .window: "trail.window"
        case .button: "trail.button"
        case .link: "trail.deep-links"
        case .text: "trail.text"
        case .textField, .textArea, .searchField: "trail.text-field"
        case .secureTextField: "trail.secure-field"
        case .image: "trail.image"
        case .switch: "trail.switch"
        case .slider: "trail.slider"
        case .picker: "trail.picker"
        case .progressIndicator: "trail.progress"
        case .list, .menu: "trail.list"
        case .listItem, .menuItem: "trail.cell"
        case .tab, .tabBar: "trail.tab-bar"
        case .navigationBar: "trail.top-bar"
        case .scrollView: "trail.scroll-area"
        case .keyboard, .key: "trail.keyboard"
        case .other: "trail.container"
        }
    }
}
