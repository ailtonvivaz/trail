import AppKit
import SwiftUI
import TrailClient

// Shared pieces of the onboarding window: brand, living background, page header, entrance.

/// The app icon's colors, shared by the onboarding's background, brand glow and primary button.
enum OnboardingPalette {
    static let graphite = Color(red: 0.07, green: 0.08, blue: 0.09)  // #121418
    static let amber = Color(red: 1, green: 0.71, blue: 0.29)  // #FFB44A
}

/// The brand: the app's own icon with its soft amber glow (`glow` 0 on a page header, 1 in a hero).
struct OnboardingBrandMark: View {
    var size: CGFloat
    var glow: Double = 1

    var body: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .frame(width: size, height: size)
            .shadow(color: OnboardingPalette.amber.opacity(0.3 * glow), radius: 12, y: 8)
            .accessibilityHidden(true)
    }
}

/// The living background of the intro and the last page: a slow mesh gradient, still with reduced
/// motion.
struct OnboardingLivingBackground: View {
    var tint: [Color]
    var reduceMotion: Bool

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let t = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate / 9
            let a = Float(sin(t)) * 0.12, b = Float(cos(t * 0.8)) * 0.12, c = Float(sin(t * 0.6 + 1)) * 0.12
            MeshGradient(width: 3, height: 3, points: [
                [0, 0], [0.5 + a, 0], [1, 0],
                [0, 0.5 + b], [0.5 + c, 0.5 - a], [1, 0.5 + c],
                [0, 1], [0.5 - b, 1], [1, 1],
            ], colors: [
                tint[0], tint[1], tint[2],
                tint[1], tint[2], tint[0],
                tint[2], tint[0], tint[1],
            ])
            .opacity(0.4)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// A page's header: room for the window's brand mark, the title and the lead.
struct OnboardingPageHeader: View {
    var title: LocalizedStringResource
    var lead: LocalizedStringResource

    /// Center of the 44 pt brand mark on every page, from the window's top.
    static let markCenterY: CGFloat = 56
    static let markSize: CGFloat = 44

    var body: some View {
        VStack(spacing: 4) {
            Color.clear.frame(width: Self.markSize, height: Self.markSize).padding(.bottom, 6)
            Text(title).obTitle()
            Text(lead).obLead()
        }
        .padding(.top, Self.markCenterY - Self.markSize / 2)
        .obEnter(0)
    }
}

// MARK: - Motion

private struct ReduceMotionKey: EnvironmentKey { static let defaultValue = false }
private struct EnterFromKey: EnvironmentKey { static let defaultValue: CGFloat = 10 }

extension EnvironmentValues {
    var obReduceMotion: Bool {
        get { self[ReduceMotionKey.self] }
        set { self[ReduceMotionKey.self] = newValue }
    }

    /// Where a page's content comes in from: below going forward, above going back.
    var obEnterFrom: CGFloat {
        get { self[EnterFromKey.self] }
        set { self[EnterFromKey.self] = newValue }
    }
}

/// A page's entrance, in two beats: the header (0), then the content (1). The footer never moves.
private struct OnboardingEnter: ViewModifier {
    var beat: Int
    @Environment(\.obReduceMotion) private var reduce
    @Environment(\.obEnterFrom) private var from
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : from)
            .onAppear {
                withAnimation(reduce ? nil : .easeOut(duration: 0.35).delay(0.14 + 0.08 * Double(beat))) { shown = true }
            }
    }
}

extension View {
    func obEnter(_ beat: Int) -> some View { modifier(OnboardingEnter(beat: beat)) }
    func obTitle() -> some View { font(.system(size: 22, weight: .bold)).multilineTextAlignment(.center) }
    func obLead() -> some View { font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center) }
}

// MARK: - Download indicator

/// The footer's view of setup running in the background, off This Mac and the last page (both show it):
/// a small ring with the percentage; a click shows each job with its own progress. It never blocks
/// Continue.
struct OnboardingDownloadIndicator: View {
    let controller: OnboardingController
    let state: DesktopAppState
    @State private var shows = false

    private var setup: PlatformSetupController { state.platformSetup }

    private var platforms: [DevicePlatform] {
        OnboardingPresentation.downloading(snapshot: setup.snapshot, skipped: controller.skipped)
    }

    var body: some View {
        Button { shows.toggle() } label: {
            HStack(spacing: 6) {
                if let fraction {
                    ProgressView(value: fraction).progressViewStyle(.circular).controlSize(.small)
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.borderless)
        .help("onboarding.downloads.in_progress")
        .accessibilityLabel("onboarding.downloads.in_progress")
        .popover(isPresented: $shows, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(platforms, id: \.self) { platform in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(platform.setupTitle).fontWeight(.medium)
                        if let fraction = setup.progress(for: platform)?.fraction {
                            ProgressView(value: fraction)
                        } else {
                            ProgressView().progressViewStyle(.linear)
                        }
                        if let detail = detail(platform) {
                            Text(detail).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(12).frame(width: 260)
        }
    }

    private func detail(_ platform: DevicePlatform) -> LocalizedStringResource? {
        setup.entry(for: platform).flatMap {
            PlatformSetupRowContent.make(entry: $0, progress: setup.progress(for: platform))?.detail
        }
    }

    /// The jobs that report a fraction, together; nil while none does (contacting, installing).
    private var fraction: Double? {
        let values = platforms.compactMap { setup.progress(for: $0)?.fraction }
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }
}
