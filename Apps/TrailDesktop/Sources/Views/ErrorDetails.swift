import AppKit
import SwiftUI
import TrailClient

// Error details: what Trail returned for an error besides its
// sentence (code, technical message, safe details, correlation id), shown under a "Details"
// disclosure with "Copy" always in reach. One component for the error alert and the canvas notice.

extension PresentationError {
    /// What the details box shows and "Copy" puts on the pasteboard: the report, then the Trail and
    /// macOS versions. Technical data in English, the same `key: value` lines the CLI prints.
    var detailsText: String {
        report.appending(Self.environmentLines).text
    }

    private static let environmentLines: [TrailErrorReport.Line] = {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info?["CFBundleVersion"] as? String ?? "unknown"
        let system = ProcessInfo.processInfo.operatingSystemVersion
        return [
            .init(key: "trail", value: "\(version) (\(build))"),
            .init(key: "macOS", value: "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"),
        ]
    }()
}

/// The disclosure's state. Alone, the lines follow the chevron. The alert sets `resize` and
/// animates its own height, so the lines stay on screen until the collapse ends.
@MainActor @Observable
final class ErrorDetailsDisclosure {
    var expanded = false
    var showsLines = false
    @ObservationIgnored var resize: ((Bool) -> Void)?

    func set(_ value: Bool) {
        expanded = value
        guard let resize else {
            showsLines = value
            return
        }
        if value { showsLines = true }
        resize(value)
    }
}

/// "Details" (closed) and "Copy"; open, the lines in the system's bordered, scrolling text box.
struct ErrorDetailsBlock: View {
    static let boxHeight: CGFloat = 96
    static let gap: CGFloat = 8

    let text: String
    @State var disclosure: ErrorDetailsDisclosure
    /// On the canvas card: the box grows and shrinks in place, clipped, so the card follows it frame
    /// by frame as the alert does. AppKit's text box does not follow a SwiftUI animation: the card
    /// would jump to its new height and the box spill over the actions under it.
    var animatesInPlace = false

    @State private var copied = false
    @State private var revealed: CGFloat = 0
    @State private var reveal: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DisclosureGroup(isExpanded: Binding(get: { disclosure.expanded }, set: { disclosure.set($0) })) {
                EmptyView()
            } label: {
                HStack {
                    Text("error.details")
                    Spacer()
                    Button(copied ? LocalizedStringResource("error.details.copied") : "error.details.copy", action: copy)
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
            }
            if animatesInPlace {
                // Out of the tree once closed: a zero-height text view would still take focus.
                if revealed > 0 {
                    ErrorDetailsTextBox(text: text, clippedBoxHeight: Self.boxHeight, topGap: Self.gap)
                        .frame(height: revealed)
                }
            } else if disclosure.showsLines {
                ErrorDetailsTextBox(text: text)
                    .frame(height: Self.boxHeight)
                    .padding(.top, Self.gap)
            }
        }
        .multilineTextAlignment(.leading)
        .onChange(of: disclosure.expanded) { _, expanded in
            guard animatesInPlace else { return }
            reveal?.cancel()
            reveal = Task { await stepReveal(to: expanded ? Self.boxHeight + Self.gap : 0) }
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }

    /// Lays the box out at each height on the way (smoothstep, 0.22 s), as the alert does.
    private func stepReveal(to target: CGFloat) async {
        let from = revealed
        let start = CACurrentMediaTime()
        while !Task.isCancelled {
            let progress = min(1, (CACurrentMediaTime() - start) / ErrorAlertPresenter.duration)
            revealed = from + (target - from) * progress * progress * (3 - 2 * progress)
            if progress >= 1 { return }
            try? await Task.sleep(for: .milliseconds(8))
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
    }
}

/// A read-only, selectable `NSTextView` in a bezeled scroll view: AppKit's own text box (as Xcode's
/// error "Details"). TextKit 1: the TextKit 2 viewport views crashed on release in the mock
/// (`EXC_BAD_ACCESS` in `-[NSView _removeFromKeyViewLoop]`).
struct ErrorDetailsTextBox: NSViewRepresentable {
    let text: String
    /// Set: the box keeps this height inside a clipping container that SwiftUI resizes, so a
    /// shorter frame cuts the box instead of squeezing it.
    var clippedBoxHeight: CGFloat?
    var topGap: CGFloat = 0

    /// Stays at the top while the box is laid out and resized, until the person scrolls it.
    final class TopAnchoredScrollView: NSScrollView {
        private var scrolledByPerson = false

        override func scrollWheel(with event: NSEvent) {
            scrolledByPerson = true
            super.scrollWheel(with: event)
        }

        override func layout() {
            super.layout()
            if !scrolledByPerson { documentView?.scroll(.zero) }
        }
    }

    final class ClipView: NSView {
        var boxHeight: CGFloat = 0
        var topGap: CGFloat = 0
        override var isFlipped: Bool { true }

        override func layout() {
            super.layout()
            subviews.first?.frame = NSRect(x: 0, y: topGap, width: bounds.width, height: boxHeight)
        }
    }

    func makeNSView(context: Context) -> NSView {
        let scroll = TopAnchoredScrollView()
        let textView = NSTextView(usingTextLayoutManager: false)
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.textContainer?.widthTracksTextView = true
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        textView.textContainerInset = NSSize(width: 2, height: 4)
        textView.string = text
        scroll.documentView = textView
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        guard let clippedBoxHeight else { return scroll }
        let clip = ClipView()
        clip.clipsToBounds = true
        clip.boxHeight = clippedBoxHeight
        clip.topGap = topGap
        clip.addSubview(scroll)
        return clip
    }

    func updateNSView(_ view: NSView, context: Context) {
        let scroll = view as? NSScrollView ?? view.subviews.first as? NSScrollView
        guard let textView = scroll?.documentView as? NSTextView, textView.string != text else { return }
        textView.string = text
    }
}

/// The error alert: the system alert (`NSAlert`, as a sheet on the window) with the details block
/// as its accessory view. `NSAlert` lays its content out by frame, so the disclosure animates by
/// laying the alert out at each height on the way: the block is clipped to the accessory view and
/// nothing is drawn over the text or the button.
@MainActor
enum ErrorAlertPresenter {
    static let duration = 0.22
    private static let width: CGFloat = 228

    static func present(
        title: LocalizedStringResource,
        error: PresentationError,
        dismissTitle: LocalizedStringResource,
        on window: NSWindow,
        completion: @escaping () -> Void
    ) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: title)
        alert.informativeText = String(localized: error.localizationKey)
        alert.addButton(withTitle: String(localized: dismissTitle))

        let text = error.detailsText
        // Measured closed, without the text box: open adds the gap and the box's fixed height.
        let collapsed = NSHostingView(rootView: block(text, disclosure: ErrorDetailsDisclosure())).fittingSize.height
        let heights = (collapsed: collapsed, expanded: collapsed + ErrorDetailsBlock.gap + ErrorDetailsBlock.boxHeight)

        let disclosure = ErrorDetailsDisclosure()
        let host = NSHostingView(rootView: block(text, disclosure: disclosure).frame(maxHeight: .infinity, alignment: .top))
        host.sizingOptions = []
        host.clipsToBounds = true
        host.frame = NSRect(x: 0, y: 0, width: width, height: heights.collapsed)
        alert.accessoryView = host

        var animation: Task<Void, Never>?
        disclosure.resize = { [weak host, weak alert, weak disclosure] expanded in
            animation?.cancel()
            animation = Task {
                guard let from = host?.frame.height else { return }
                let to = expanded ? heights.expanded : heights.collapsed
                let start = CACurrentMediaTime()
                while !Task.isCancelled {
                    let progress = min(1, (CACurrentMediaTime() - start) / duration)
                    let eased = progress * progress * (3 - 2 * progress)
                    host?.frame.size.height = from + (to - from) * eased
                    // SwiftUI places the block for the new height now, not at the next display.
                    host?.layoutSubtreeIfNeeded()
                    alert?.layout()
                    if progress >= 1 { break }
                    try? await Task.sleep(for: .milliseconds(8))
                }
                if !Task.isCancelled, !expanded { disclosure?.showsLines = false }
            }
        }

        alert.beginSheetModal(for: window) { _ in
            animation?.cancel()
            completion()
        }
        return alert
    }

    private static func block(_ text: String, disclosure: ErrorDetailsDisclosure) -> some View {
        ErrorDetailsBlock(text: text, disclosure: disclosure)
            .frame(width: width)
    }
}

extension View {
    /// Presents `error` in the error alert (title, the error's sentence, "Details" + "Copy", one
    /// button) while it is non-nil; `onDismiss` runs when the person closes it.
    func errorAlert(
        _ title: LocalizedStringResource = "error.title",
        error: PresentationError?,
        dismissTitle: LocalizedStringResource = "action.ok",
        onDismiss: @escaping () -> Void
    ) -> some View {
        modifier(ErrorAlertModifier(title: title, error: error, dismissTitle: dismissTitle, onDismiss: onDismiss))
    }
}

private struct ErrorAlertModifier: ViewModifier {
    let title: LocalizedStringResource
    let error: PresentationError?
    let dismissTitle: LocalizedStringResource
    let onDismiss: () -> Void

    @State private var window: NSWindow?
    @State private var presented: (id: PresentationError.ID, alert: NSAlert)?

    func body(content: Content) -> some View {
        content
            .background(ErrorAlertWindowReader(window: $window))
            .onChange(of: error?.id, initial: true) { sync() }
            .onChange(of: window) { sync() }
    }

    private func sync() {
        if let presented, presented.id != error?.id {
            // Cleared or replaced from outside: close it without reporting a dismissal.
            self.presented = nil
            presented.alert.window.sheetParent?.endSheet(presented.alert.window)
        }
        guard let error, presented == nil, let window else { return }
        let id = error.id
        let alert = ErrorAlertPresenter.present(
            title: title,
            error: error,
            dismissTitle: dismissTitle,
            on: window
        ) {
            guard presented?.id == id else { return }
            presented = nil
            onDismiss()
        }
        presented = (id, alert)
    }
}

/// The `NSWindow` a SwiftUI view sits in, for the sheet AppKit presents.
private struct ErrorAlertWindowReader: NSViewRepresentable {
    @Binding var window: NSWindow?

    func makeNSView(context: Context) -> NSView {
        WindowObservingView { window = $0 }
    }

    func updateNSView(_ view: NSView, context: Context) {}

    final class WindowObservingView: NSView {
        let onWindow: (NSWindow?) -> Void

        init(onWindow: @escaping (NSWindow?) -> Void) {
            self.onWindow = onWindow
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let window = window
            DispatchQueue.main.async { [onWindow] in onWindow(window) }
        }
    }
}

/// A failure's Details and Copy on a canvas notice (`CanvasNoticeContent`'s accessory), growing in
/// place; a new failure starts closed.
struct NoticeErrorDetails: View {
    let error: PresentationError

    var body: some View {
        ErrorDetailsBlock(text: error.detailsText, disclosure: ErrorDetailsDisclosure(), animatesInPlace: true)
            .id(error.id)
    }
}
