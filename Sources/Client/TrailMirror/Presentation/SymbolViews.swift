import SwiftUI

// SwiftUI's `systemImage:` initializers for a symbol that may be Trail's own: `symbol:` takes any name `DeviceSymbol` draws.

extension Image {
    public init(symbol name: String) {
        self = DeviceSymbol.image(name)
    }
}

extension Label where Title == Text, Icon == Image {
    public init(_ title: LocalizedStringResource, symbol: String) {
        self.init { Text(title) } icon: { Image(symbol: symbol) }
    }

    @_disfavoredOverload
    public init(_ title: some StringProtocol, symbol: String) {
        self.init { Text(title) } icon: { Image(symbol: symbol) }
    }
}

extension Button where Label == SwiftUI.Label<Text, Image> {
    public init(
        _ title: LocalizedStringResource, symbol: String, role: ButtonRole? = nil, action: @escaping () -> Void
    ) {
        self.init(role: role, action: action) { SwiftUI.Label(title, symbol: symbol) }
    }

    @_disfavoredOverload
    public init(
        _ title: some StringProtocol, symbol: String, role: ButtonRole? = nil, action: @escaping () -> Void
    ) {
        self.init(role: role, action: action) { SwiftUI.Label(title, symbol: symbol) }
    }
}

extension Menu where Label == SwiftUI.Label<Text, Image> {
    public init(_ title: LocalizedStringResource, symbol: String, @ViewBuilder content: () -> Content) {
        self.init(content: content) { SwiftUI.Label(title, symbol: symbol) }
    }
}

extension Toggle where Label == SwiftUI.Label<Text, Image> {
    public init(_ title: LocalizedStringResource, symbol: String, isOn: Binding<Bool>) {
        self.init(isOn: isOn) { SwiftUI.Label(title, symbol: symbol) }
    }
}

extension Picker where Label == SwiftUI.Label<Text, Image> {
    public init(
        _ title: LocalizedStringResource, symbol: String, selection: Binding<SelectionValue>,
        @ViewBuilder content: () -> Content
    ) {
        self.init(selection: selection, content: content) { SwiftUI.Label(title, symbol: symbol) }
    }
}

extension ContentUnavailableView where Label == SwiftUI.Label<Text, Image>, Description == Text?, Actions == EmptyView {
    public init(_ title: LocalizedStringResource, symbol: String, description: Text? = nil) {
        self.init { SwiftUI.Label(title, symbol: symbol) } description: { description }
    }
}
