import SwiftUI
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

/// A notice floating over the device canvas, holding any content: a drop target, a long
/// operation, its result, a prompt that needs an answer (install, biometrics…). It is never tied
/// to the screen rect, since the screen can be in any state or size (portrait, landscape, Duo
/// open or closed, 3D); it sits over the device area on glass tinted by the window background,
/// which reads near black in dark mode and near white in light.
public struct CanvasNotice<Content: View>: View {
    @ViewBuilder let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        content
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: 280)
            .glassEffect(.canvasNotice, in: .rect(cornerRadius: 16))
    }
}

/// The standard content of a `CanvasNotice`: a spinner while something happens, or an icon,
/// then the title, an optional detail, the app's accessory and the actions.
public struct CanvasNoticeContent<Actions: View, Accessory: View>: View {
    var systemImage: String?
    var showsProgress = false
    let title: LocalizedStringResource
    var detail: LocalizedStringResource?
    /// A folder the notice points at, shown as the folder symbol and its path; VoiceOver reads
    /// `locationAccessibilityLabel` instead.
    var location: String?
    var locationAccessibilityLabel: LocalizedStringResource?
    /// What the app adds between the words and the actions, so the actions stay the last thing in
    /// the card (the Desktop: an error's Details and Copy).
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var actions: Actions

    public init(
        systemImage: String? = nil,
        showsProgress: Bool = false,
        title: LocalizedStringResource,
        detail: LocalizedStringResource? = nil,
        location: String? = nil,
        locationAccessibilityLabel: LocalizedStringResource? = nil,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder actions: () -> Actions
    ) {
        self.systemImage = systemImage
        self.showsProgress = showsProgress
        self.title = title
        self.detail = detail
        self.location = location
        self.locationAccessibilityLabel = locationAccessibilityLabel
        self.accessory = accessory()
        self.actions = actions()
    }

    public var body: some View {
        VStack(spacing: 8) {
            if showsProgress {
                ProgressView()
            } else if let systemImage {
                Image(symbol: systemImage)
                    .font(.title)
                    .symbolRenderingMode(.multicolor)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(.headline)
            if let detail {
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let location {
                Label(location, systemImage: "folder")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(locationAccessibilityLabel.map { Text($0) } ?? Text(verbatim: location))
            }
            if Accessory.self != EmptyView.self {
                accessory
                    .padding(.top, 4)
            }
            if Actions.self != EmptyView.self {
                // Side by side when they fit; stacked otherwise, never truncated (the biometric
                // prompt's three answers don't fit the notice's width in a row).
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { actions }
                    VStack(spacing: 6) { actions }
                }
                .padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
    }
}

extension CanvasNoticeContent where Accessory == EmptyView {
    public init(
        systemImage: String? = nil,
        showsProgress: Bool = false,
        title: LocalizedStringResource,
        detail: LocalizedStringResource? = nil,
        location: String? = nil,
        locationAccessibilityLabel: LocalizedStringResource? = nil,
        @ViewBuilder actions: () -> Actions
    ) {
        self.init(
            systemImage: systemImage,
            showsProgress: showsProgress,
            title: title,
            detail: detail,
            location: location,
            locationAccessibilityLabel: locationAccessibilityLabel,
            accessory: { EmptyView() },
            actions: actions
        )
    }
}

extension CanvasNoticeContent where Actions == EmptyView, Accessory == EmptyView {
    public init(
        systemImage: String? = nil,
        showsProgress: Bool = false,
        title: LocalizedStringResource,
        detail: LocalizedStringResource? = nil
    ) {
        self.init(systemImage: systemImage, showsProgress: showsProgress, title: title, detail: detail) {
            EmptyView()
        }
    }
}

/// A status on the same glass, as a capsule: the screen is live and only something is missing, with at most one
/// action; or a passing toast (`CanvasToast`). A round leading item (a capture's thumbnail, a symbol) and the
/// buttons at the end sit concentric with the capsule: 4 pt from its edge on every side, as tall as the text plus
/// the vertical padding they eat into, so the pill keeps the height of a plain one and the optical gap is the same
/// on the side as above and below, with one line or two.
public struct CanvasStatusPill<Leading: View, Content: View>: View {
    private let leading: Leading?
    private let content: Content
    /// Buttons at the end, given the concentric side they must take.
    private var trailing: ((CGFloat) -> AnyView)?
    /// The text's height, measured: one line or two.
    @State private var textHeight: CGFloat = Self.lineHeight

    private static var horizontalPadding: CGFloat { 14 }
    private static var verticalPadding: CGFloat { 8 }
    private static var roundInset: CGFloat { 4 }

    public init(@ViewBuilder content: () -> Content) where Leading == EmptyView {
        leading = nil
        self.content = content()
    }

    public init(@ViewBuilder roundLeading: () -> Leading, @ViewBuilder content: () -> Content) {
        leading = roundLeading()
        self.content = content()
    }

    /// The same pill with concentric buttons at its end (none when `present` is false); `side` is the height they
    /// take.
    public func trailingButtons<Buttons: View>(
        when present: Bool = true,
        @ViewBuilder _ buttons: @escaping (_ side: CGFloat) -> Buttons
    ) -> Self {
        guard present else { return self }
        var copy = self
        copy.trailing = { AnyView(buttons($0)) }
        return copy
    }

    /// One callout line, before the text is measured.
    private static var lineHeight: CGFloat {
        #if canImport(AppKit)
        let font = NSFont.preferredFont(forTextStyle: .callout)
        return ceil(NSLayoutManager().defaultLineHeight(for: font))
        #else
        return ceil(UIFont.preferredFont(forTextStyle: .callout).lineHeight)
        #endif
    }

    /// The concentric items' side: the pill's height less the inset above and below.
    private var side: CGFloat { textHeight + 2 * (Self.verticalPadding - Self.roundInset) }

    public var body: some View {
        HStack(spacing: 8) {
            if let leading {
                leading
                    .frame(width: side, height: side)
                    .clipShape(.circle)
                    // Into the vertical padding: the round item never makes the pill taller.
                    .padding(.vertical, Self.roundInset - Self.verticalPadding)
            }
            // Measure the row as a single view even when the builder supplies several siblings.
            HStack(spacing: 8) { content }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { textHeight = $0 }
            if let trailing {
                HStack(spacing: 2) { trailing(side) }
                    .frame(height: side)
                    .padding(.vertical, Self.roundInset - Self.verticalPadding)
            }
        }
        .font(.callout)
        .padding(.leading, leading == nil ? Self.horizontalPadding : Self.roundInset)
        .padding(.trailing, trailing == nil ? Self.horizontalPadding : Self.roundInset)
        .padding(.vertical, Self.verticalPadding)
        .glassEffect(.canvasNotice, in: .capsule)
        .accessibilityElement(children: .contain)
    }
}

/// Marks where a dragged file lands: the system's dashed drop zone around the device area.
public struct CanvasDropZone: View {
    public init() {}

    public var body: some View {
        RoundedRectangle(cornerRadius: 24)
            .fill(.tint.opacity(0.06))
            .strokeBorder(.tint, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
            .allowsHitTesting(false)
    }
}

/// The glass of canvas notices and status pills: regular, tinted by the window background, so it
/// reads as a plain card over a light screen.
extension Glass {
    static var canvasNotice: Glass { .regular.tint(Color.canvasNoticeTint) }
}

extension Color {
    /// The glass tint of canvas notices: the window background, near black in dark mode and
    /// near white in light.
    static var canvasNoticeTint: Color {
        #if canImport(AppKit)
        Color(nsColor: .windowBackgroundColor).opacity(0.5)
        #else
        Color(uiColor: .systemBackground).opacity(0.5)
        #endif
    }
}
