import SwiftUI

/// The symbol at a device row's trailing edge.
public enum DeviceRowIndicator: Equatable, Sendable {
    /// A transition (starting, stopping, opening, reconnecting): a spinner.
    case busy
    /// What the list's order and group do not say (in use elsewhere, needs attention, the route a
    /// physical device is connected by): an SF Symbol.
    case symbol(String)
}

/// What a device row shows, the same on the Desktop sidebar and the iPhone and iPad list. All text
/// comes from the caller: this package carries none.
public struct DeviceRowPresentation: Equatable, Sendable {
    /// The hardware symbol `DeviceArtwork` draws.
    public var artworkSymbol: String
    /// The device is running: its artwork shows the lit screen.
    public var isActive: Bool
    public var name: String
    /// The name reads secondary (a physical device the Mac does not reach).
    public var isNameSecondary: Bool
    /// The OS the device runs ("iOS 27.2"), under the name.
    public var subtitle: String
    /// The trailing column: a spinner in a transition, a symbol, or nothing.
    public var indicator: DeviceRowIndicator?
    /// What the indicator means, as its tooltip on a pointer platform.
    public var indicatorHelp: LocalizedStringResource?
    /// Not usable now (unavailable runtime, Mac that does not answer).
    public var isDimmed: Bool
    public var accessibilityLabel: String
    public var accessibilityValue: LocalizedStringResource
    /// Tooltip on a pointer platform.
    public var help: String?

    public init(
        artworkSymbol: String,
        isActive: Bool,
        name: String,
        subtitle: String,
        isNameSecondary: Bool = false,
        indicator: DeviceRowIndicator? = nil,
        indicatorHelp: LocalizedStringResource? = nil,
        isDimmed: Bool,
        accessibilityLabel: String,
        accessibilityValue: LocalizedStringResource,
        help: String? = nil
    ) {
        self.artworkSymbol = artworkSymbol
        self.isActive = isActive
        self.name = name
        self.subtitle = subtitle
        self.isNameSecondary = isNameSecondary
        self.indicator = indicator
        self.indicatorHelp = indicatorHelp
        self.isDimmed = isDimmed
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityValue = accessibilityValue
        self.help = help
    }
}

/// A device in a list: artwork, name, OS, then what the caller adds (a badge) and a fixed-width
/// trailing column, so the spinner and the symbols line up (as the Finder sidebar's eject).
public struct DeviceRow<Accessory: View>: View {
    private let presentation: DeviceRowPresentation
    private let accessory: Accessory

    @ScaledMetric(relativeTo: .body) private var nameSize = Self.baseNameSize
    @ScaledMetric(relativeTo: .footnote) private var subtitleSize = Self.baseSubtitleSize

    public init(
        _ presentation: DeviceRowPresentation,
        @ViewBuilder accessory: () -> Accessory
    ) {
        self.presentation = presentation
        self.accessory = accessory()
    }

    public var body: some View {
        HStack(spacing: 10) {
            DeviceArtwork(symbol: presentation.artworkSymbol, isActive: presentation.isActive)

            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: presentation.name)
                    .font(.system(size: nameSize, weight: .medium))
                    .foregroundStyle(presentation.isNameSecondary ? .secondary : .primary)
                Text(verbatim: presentation.subtitle)
                    .font(.system(size: subtitleSize))
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)

            accessory
            indicator
        }
        .padding(.vertical, 6)
        .opacity(presentation.isDimmed ? 0.55 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: presentation.accessibilityLabel))
        .accessibilityValue(Text(presentation.accessibilityValue))
        .help(presentation.help ?? "")
    }

    private var indicator: some View {
        Group {
            switch presentation.indicator {
            case .busy:
                ProgressView()
                    .controlSize(.mini)
                    .help(presentation.indicatorHelp.map { Text($0) } ?? Text(verbatim: ""))
            case let .symbol(symbol):
                Image(systemName: symbol)
                    .foregroundStyle(.secondary)
                    .help(presentation.indicatorHelp.map { Text($0) } ?? Text(verbatim: ""))
            case nil:
                Color.clear
            }
        }
        .frame(width: 18)
    }

    // The Mac list is set in 13 and 11 pt, the sidebar's size; a touch screen reads one step
    // larger and scales with Dynamic Type.
    #if os(macOS)
    private static var baseNameSize: CGFloat { 13 }
    private static var baseSubtitleSize: CGFloat { 11 }
    #else
    private static var baseNameSize: CGFloat { 17 }
    private static var baseSubtitleSize: CGFloat { 13 }
    #endif
}

public extension DeviceRow where Accessory == EmptyView {
    init(_ presentation: DeviceRowPresentation) {
        self.init(presentation) { EmptyView() }
    }
}
