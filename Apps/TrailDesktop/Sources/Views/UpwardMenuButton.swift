import AppKit
import SwiftUI

/// A toolbar button whose menu opens above it, the native `NSMenu` placed by Trail. The device
/// controls sit at the bottom of the window: a SwiftUI `Menu` opens under its button, so near
/// the bottom of a display with another display under it macOS moved it above the top of the
/// upper display and closed it (measured: y −193 → −1362, then faded). Opening
/// upward keeps it on the button's own display.
struct UpwardMenuButton: View {
    let title: LocalizedStringResource
    let systemImage: String
    let items: () -> [UpwardMenuItem]
    @State private var anchor = UpwardMenuAnchor()

    var body: some View {
        Button(title, systemImage: systemImage) {
            anchor.popUp(items())
        }
        .background(UpwardMenuAnchorView(anchor: anchor))
    }
}

enum UpwardMenuItem {
    case action(title: String, systemImage: String, isEnabled: Bool = true, perform: @MainActor () -> Void)
    case separator
}

@MainActor
final class UpwardMenuAnchor {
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
            case let .action(title, systemImage, isEnabled, perform):
                let handler = UpwardMenuHandler(perform: perform)
                let menuItem = NSMenuItem(
                    title: title,
                    action: #selector(UpwardMenuHandler.invoke),
                    keyEquivalent: ""
                )
                menuItem.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil)
                menuItem.isEnabled = isEnabled
                // The item keeps its handler alive; `target` alone is weak.
                menuItem.representedObject = handler
                menuItem.target = handler
                menu.addItem(menuItem)
            }
        }
        // `at` is the menu's top-left corner in the view's coordinates: one menu height plus
        // the gap above the button's top edge.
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
