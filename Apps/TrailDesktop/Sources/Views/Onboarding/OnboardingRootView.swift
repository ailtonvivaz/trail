import SwiftUI

/// The first-launch window's content: the intro layer, the pages, the brand mark and the footer.
struct OnboardingRootView: View {
    @Bindable var controller: OnboardingController
    let state: DesktopAppState
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var arrived = false

    // The move between pages, in one place. Nothing waits for a spring: fades are tweens, only the
    // brand mark is a spring, and the next page is on its way before the old one is gone.
    //   0 ms    old page fades out (ease-in, 160 ms); leaving the intro, its text fades (180 ms) and the
    //           rows go (`OnboardingIntroLayer`, 300-420 ms); the living background fades (ease-in-out,
    //           500 ms); the brand mark starts for its place on the next page (spring, 550 ms, bounce 0.12)
    //   140 ms  the next page's header comes in (ease-out, 350 ms, 10 pt)
    //   220 ms  its content follows (ease-out, 350 ms, 10 pt): all still by 570 ms
    // Going back the next page comes from above; back to the intro, rows and text return.

    var body: some View {
        let step = controller.current
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            ZStack {
                // The intro and the last page are the bookends: both on the living background.
                if step == .intro || step == .done {
                    OnboardingLivingBackground(tint: Self.tint, reduceMotion: reduce)
                        .transition(.opacity)
                }
            }
            .animation(reduce ? nil : .easeInOut(duration: 0.5), value: step)
            OnboardingIntroLayer(active: step == .intro)
                .frame(maxHeight: .infinity, alignment: .top)
            VStack(spacing: 0) {
                page(step)
                    .id(step)
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
                    // Top-aligned: a tall page never pushes its header off the brand mark's height.
                    .frame(width: 720).frame(maxHeight: .infinity, alignment: .top)
                    .clipped()
                OnboardingFooter(controller: controller, state: state)
                    .frame(width: 720, height: 60)
            }
            brandMark(step)
        }
        .frame(width: 720, height: 600)
        // Flexible outside: the hosting view's minimum would be the 600 pt plus the title bar's safe
        // area, and Auto Layout grew the window to 632 (an empty band under the footer).
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
        .animation(reduce ? nil : .easeIn(duration: 0.16), value: step)
        .environment(\.obReduceMotion, reduce)
        .environment(\.obEnterFrom, controller.goingBack ? -10 : 10)
        .onAppear { arrived = true }
    }

    // MARK: Brand mark

    /// One mark for the whole window: large in the intro, then the 44 pt header of every page.
    private func brandMark(_ step: OnboardingPresentation.Step) -> some View {
        let small = OnboardingPageHeader.markSize / 92
        var center = CGPoint(x: 360, y: OnboardingPageHeader.markCenterY)
        var scale = small, glow = 0.0
        if step == .intro {
            center.y = OnboardingIntroLayer.markCenterY
            scale = 1
            glow = 1
        } else if step == .done {
            center.y = OnboardingDonePage.markCenterY
            scale = OnboardingDonePage.markSize / 92
            glow = 1
        } else if step == .agents {
            // The bridge: mark, dashed line, one generic agent tile; the mark is its first part.
            center.x = 360 - OnboardingAgentsPage.bridgeWidth / 2 + OnboardingPageHeader.markSize / 2
        }
        return OnboardingBrandMark(size: 92, glow: glow)
            .scaleEffect(arrived ? scale : scale * 0.88)
            .opacity(arrived ? 1 : 0)
            .position(center)
            .animation(reduce ? nil : .spring(duration: 0.55, bounce: 0.12), value: step)
            .animation(reduce ? nil : .spring(duration: 0.6, bounce: 0.2), value: arrived)
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private func page(_ step: OnboardingPresentation.Step) -> some View {
        switch step {
        case .intro: Color.clear  // the intro is the window's layer under the pages
        case .mac: OnboardingThisMacPage(controller: controller, state: state)
        case .agents: OnboardingAgentsPage(state: state)
        case .done: OnboardingDonePage(controller: controller, state: state)
        }
    }

    /// The icon's palette: graphite, burnt amber and petrol (amber's complement, so it stays alive).
    private static let tint = [OnboardingPalette.graphite, Color(red: 0.78, green: 0.48, blue: 0.12),
                               Color(red: 0.05, green: 0.42, blue: 0.47)]
}

// MARK: - Footer

/// Transparent footer: Back on the left, dots centered in the window, the action on the right. The
/// primary action follows state.
struct OnboardingFooter: View {
    @Bindable var controller: OnboardingController
    let state: DesktopAppState

    private var onIntro: Bool { controller.current == .intro }

    /// Back on the left, dots centered, the primary action on the right. On the intro the primary
    /// action is Get Started, alone and centered (no dots, no Back); going on, the same button slides
    /// to the right and becomes Continue.
    var body: some View {
        ZStack {
            HStack(spacing: 10) {
                if controller.canGoBack {
                    Button("onboarding.footer.back") { controller.back() }.transition(.opacity)
                }
                background
                Spacer(minLength: 12)
            }
            HStack(spacing: 5) {
                // The intro is not a page: the first dot is the page after it.
                ForEach(1 ..< controller.steps.count, id: \.self) { i in
                    Circle().fill(i == controller.stepIndex ? AnyShapeStyle(.primary) : AnyShapeStyle(.quaternary))
                        .frame(width: 7, height: 7)
                }
            }
            .opacity(onIntro ? 0 : 1)
            .accessibilityHidden(true)
            // One button for every page, so it moves instead of being replaced; Return presses it.
            Button { primaryAction() } label: {
                Text(primaryTitle).frame(minWidth: onIntro ? 160 : nil)
            }
            .buttonStyle(OnboardingPrimaryButtonStyle())
            .keyboardShortcut(.defaultAction)
            .disabled(!canContinue)
            .frame(maxWidth: .infinity, alignment: onIntro ? .center : .trailing)
        }
        // Native capsule buttons, extra large, as Apple's welcome windows on macOS 26+.
        .controlSize(.extraLarge)
        .buttonBorderShape(.capsule)
        .padding(.horizontal, 20)
        .animation(.smooth(duration: 0.45), value: controller.stepIndex)
    }

    /// Setup keeps going on every page: off This Mac and the last page (both show it), a small ring
    /// with the percentage; a click shows what is running.
    @ViewBuilder
    private var background: some View {
        if controller.current != .mac, controller.current != .done,
           !OnboardingPresentation.downloading(snapshot: state.platformSetup.snapshot, skipped: controller.skipped).isEmpty
        {
            OnboardingDownloadIndicator(controller: controller, state: state)
        }
    }

    private var primaryTitle: LocalizedStringResource {
        if onIntro { return "onboarding.footer.get_started" }
        return controller.isLast ? handOffTitle : "onboarding.footer.continue"
    }

    /// On the last page the button is the hand-off: the app. It never
    /// waits for a download.
    private func primaryAction() {
        if controller.isLast { controller.finish() } else { controller.next() }
    }

    /// This Mac waits for a start (a platform ready or on its way), never for a download to end.
    private var canContinue: Bool {
        guard controller.current == .mac, !controller.isLast else { return true }
        return OnboardingPresentation.hasStarted(
            snapshot: state.platformSetup.snapshot, skipped: controller.skipped,
            physicalReady: state.onboardingPhone.isReady, engineStarted: state.platformSetup.hasStartedEngine
        )
    }

    /// Always the app. The window still opens on the device that is ready (the
    /// hand-off picks it); the cards name no device, so the button does not either.
    private var handOffTitle: LocalizedStringResource { "onboarding.footer.open_app" }
}

/// The footer's primary button, drawn in SwiftUI so it can slide and change its title with the page
/// (the AppKit-backed `.borderedProminent` jumps). Matches the native extra-large capsule: the icon's
/// amber fill, graphite body text (the size of the native Back), 36 pt high; dimmed while pressed or disabled.
struct OnboardingPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body)
            .foregroundStyle(OnboardingPalette.graphite)
            .contentTransition(.interpolate)
            .padding(.horizontal, 18)
            .frame(height: 36)
            .background(Capsule().fill(OnboardingPalette.amber))
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
            .contentShape(Capsule())
    }
}
