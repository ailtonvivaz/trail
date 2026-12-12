import SwiftUI
import TrailMirror

#if os(macOS)
import AppKit
#endif

/// A toolbar button whose menu opens above it on macOS via native `NSMenu` (keeping bottom-bar
/// menus inside the button's display even when another display sits below) and uses a native
/// SwiftUI `Menu` on iOS/iPadOS.
public struct UpwardMenuButton: View {
    public let title: LocalizedStringResource
    public let systemImage: String
    public var isTinted = false
    public let items: () -> [UpwardMenuItem]
    #if os(macOS)
    @State private var anchor = UpwardMenuAnchor()
    #endif

    public init(
        title: LocalizedStringResource,
        systemImage: String,
        isTinted: Bool = false,
        items: @escaping () -> [UpwardMenuItem]
    ) {
        self.title = title
        self.systemImage = systemImage
        self.isTinted = isTinted
        self.items = items
    }

    public var body: some View {
        #if os(macOS)
        Button {
            anchor.popUp(items())
        } label: {
            Label {
                Text(title)
            } icon: {
                DeviceSymbol.image(systemImage)
            }
        }
        .buttonStyle(ControlPillButtonStyle(isTinted: isTinted))
        .background(UpwardMenuAnchorView(anchor: anchor))
        #else
        Menu {
            ForEach(Array(items().enumerated()), id: \.offset) { _, item in
                switch item {
                case .separator:
                    Divider()
                case let .action(itemTitle, itemImage, isEnabled, checked, perform):
                    Toggle(isOn: Binding {
                        checked
                    } set: { _ in
                        perform()
                    }) {
                        Label {
                            Text(verbatim: itemTitle)
                        } icon: {
                            DeviceSymbol.image(itemImage)
                        }
                    }
                    .disabled(!isEnabled)
                }
            }
        } label: {
            Label {
                Text(title)
            } icon: {
                DeviceSymbol.image(systemImage)
            }
        }
        .menuIndicator(.hidden)
        .foregroundStyle(isTinted ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        #endif
    }
}

public enum UpwardMenuItem {
    case action(
        title: String,
        systemImage: String,
        isEnabled: Bool = true,
        checked: Bool = false,
        perform: @MainActor () -> Void
    )
    case separator
}

#if os(macOS)
@MainActor
private final class UpwardMenuAnchor {
    weak var view: NSView?

    /// The gap between the button's top and the menu's bottom.
    private static let gap: CGFloat = 6

    func popUp(_ items: [UpwardMenuItem]) {
        guard let view else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in items {
            switch item {
            case .separator:
                menu.addItem(.separator())
            case let .action(title, systemImage, isEnabled, checked, perform):
                let handler = UpwardMenuHandler(perform: perform)
                let menuItem = NSMenuItem(
                    title: title,
                    action: #selector(UpwardMenuHandler.invoke),
                    keyEquivalent: ""
                )
                menuItem.image = DeviceSymbol.menuImage(systemImage)
                menuItem.isEnabled = isEnabled
                menuItem.state = checked ? .on : .off
                menuItem.representedObject = handler
                menuItem.target = handler
                menu.addItem(menuItem)
            }
        }
        let lift = menu.size.height + Self.gap
        let top = view.isFlipped ? -lift : view.bounds.height + lift
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: top), in: view)
    }
}

private final class UpwardMenuHandler: NSObject {
    let perform: @MainActor () -> Void

    init(perform: @escaping @MainActor () -> Void) {
        self.perform = perform
    }

    @MainActor @objc func invoke() {
        perform()
    }
}

private struct UpwardMenuAnchorView: NSViewRepresentable {
    let anchor: UpwardMenuAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        anchor.view = nsView
    }
}
#endif
