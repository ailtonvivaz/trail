import SwiftUI
import TrailMirror

/// A transient notice on the device canvas: it leaves by itself. Every toast uses this one component and shows in
/// one place, right above the device controls (`DeviceCanvas`), so none covers the controls or another notice.
/// Status that lasts while something lasts (a crash, a link opening, an offer while recording) is a status pill, not
/// a toast.
public struct CanvasToast: Identifiable {
    public enum Leading {
        /// An SF Symbol, secondary.
        case symbol(String)
        /// A round picture (a capture's screen).
        case image(Image)
        case scan
    }

    /// A new id is a new toast (it slides in); the same id updates the one showing in place.
    public let id: String
    public var leading: Leading?
    public var title: LocalizedStringResource
    /// The tooltip of the toast when it has an action.
    public var help: LocalizedStringResource?
    /// The whole toast is a button when set: it opens what it announces.
    public var action: (@MainActor () -> Void)?
    /// A button at the end ("View"), in the app pill's style, when the toast offers one thing besides opening.
    public var button: (title: LocalizedStringResource, perform: @MainActor () -> Void)?
    /// The ✕ at the end. A saved capture has none: it leaves by itself.
    public var closable: Bool
    /// How long it stays once nobody hovers it; `nil` when its owner times it.
    public var lifetime: Duration?
    /// Takes it away (its close button, or its lifetime).
    public var dismiss: @MainActor () -> Void

    public init(
        id: String,
        leading: Leading? = nil,
        title: LocalizedStringResource,
        help: LocalizedStringResource? = nil,
        lifetime: Duration? = .seconds(4),
        closable: Bool = true,
        button: (title: LocalizedStringResource, perform: @MainActor () -> Void)? = nil,
        action: (@MainActor () -> Void)? = nil,
        dismiss: @escaping @MainActor () -> Void
    ) {
        self.id = id
        self.leading = leading
        self.title = title
        self.help = help
        self.lifetime = lifetime
        self.closable = closable
        self.button = button
        self.action = action
        self.dismiss = dismiss
    }
}

/// The canvas's toast slot: the toast's bottom sits `spacing` above the top of the view it overlays (the device
/// controls).
struct CanvasToastHost: View {
    let toast: CanvasToast?
    let spacing: CGFloat

    var body: some View {
        ZStack {
            if let toast {
                CanvasToastView(toast: toast)
                    .id(toast.id)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .fixedSize()
        .alignmentGuide(.top) { $0[.bottom] + spacing }
        .animation(.smooth(duration: 0.35), value: toast?.id)
    }
}

/// One toast: leading symbol or round picture and the buttons at the end, all concentric with the capsule
/// (`CanvasStatusPill`), one line. Hovering holds it.
public struct CanvasToastView: View {
    let toast: CanvasToast
    @State private var hovering = false

    public init(toast: CanvasToast) {
        self.toast = toast
    }

    public var body: some View {
        pill
            .lineLimit(1)
            .overlay {
                Capsule().fill(.secondary.opacity(hovering && toast.action != nil ? 0.15 : 0)).allowsHitTesting(false)
            }
            .contentShape(.capsule)
            .fixedSize()
            .onHover { hovering = $0 }
            .animation(.snappy(duration: 0.15), value: hovering)
            // A toast updated in place with a new lifetime (a capture's preview, then the saved capture) starts
            // its time over.
            .task(id: Timer(hovering: hovering, lifetime: toast.lifetime)) {
                guard !hovering, let lifetime = toast.lifetime else { return }
                // Hovering cancels this wait; a cancelled sleep must not fall through to dismiss.
                guard (try? await Task.sleep(for: lifetime)) != nil else { return }
                toast.dismiss()
            }
    }

    private struct Timer: Hashable {
        let hovering: Bool
        let lifetime: Duration?
    }

    @ViewBuilder
    private var pill: some View {
        if let action = toast.action {
            Button(action: action) { content }
                .buttonStyle(.plain)
                .help(toast.help.map { Text($0) } ?? Text(verbatim: ""))
                .linkPointer()
        } else {
            content
        }
    }

    private var hasButtons: Bool { toast.button != nil || toast.closable }

    @ViewBuilder
    private var content: some View {
        switch toast.leading {
        case .scan:
            CanvasStatusPill {
                Circle().fill(.cyan.opacity(0.2))
                    .overlay { Circle().fill(.cyan).padding(6) }
            } content: {
                Text(toast.title)
            }
        case .image(let image):
            CanvasStatusPill {
                image
                    .resizable()
                    .scaledToFill()
                    .overlay(Circle().strokeBorder(.separator))
            } content: {
                Text(toast.title)
            }
            .trailingButtons(when: hasButtons) { buttons(side: $0) }
        case .symbol(let name):
            // The symbol takes the round slot too: as far from the side as from the top and bottom.
            CanvasStatusPill {
                Image(symbol: name).foregroundStyle(.secondary).accessibilityHidden(true)
            } content: {
                Text(toast.title)
            }
            .trailingButtons(when: hasButtons) { buttons(side: $0) }
        case nil:
            CanvasStatusPill { Text(toast.title) }
                .trailingButtons(when: hasButtons) { buttons(side: $0) }
        }
    }

    /// The button and the ✕: the app pill's buttons at the pill's concentric size.
    @ViewBuilder
    private func buttons(side: CGFloat) -> some View {
        if let button = toast.button {
            Button { button.perform() } label: { Text(button.title) }
                .buttonStyle(ControlPillButtonStyle(wide: true, side: side))
                .foregroundStyle(.tint)
        }
        if toast.closable {
            Button { toast.dismiss() } label: { Label { Text("toast.close") } icon: { Image(systemName: "xmark") } }
                .labelStyle(.iconOnly)
                .buttonStyle(ControlPillButtonStyle(side: side))
                .help(Text("toast.close"))
        }
    }
}
