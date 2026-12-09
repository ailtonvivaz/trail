import SwiftUI

/// A feature name in the intro's marquee. `bright` marks the feature's own (about one in three per
/// row): it never changes on screen, so a row loops with no flash.
struct OnboardingFeature: Hashable {
    var name: LocalizedStringResource
    var bright = false

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.name.key == rhs.name.key && lhs.bright == rhs.bright }
    func hash(into hasher: inout Hasher) {
        hasher.combine(name.key)
        hasher.combine(bright)
    }
}

private func f(_ name: LocalizedStringResource) -> OnboardingFeature { OnboardingFeature(name: name) }
private func hi(_ name: LocalizedStringResource) -> OnboardingFeature { OnboardingFeature(name: name, bright: true) }

/// What Trail does, one group per row (names from the Desktop's catalog). Every row has its own
/// words, so no name shows twice on screen.
let onboardingFeatureRows: [[OnboardingFeature]] = [
    [hi("onboarding.feature.logs"), f("onboarding.feature.codex"), f("onboarding.feature.asyncstorage"), f("onboarding.feature.agent_skill"), hi("onboarding.feature.network_conditions"), f("onboarding.feature.crashes_by_version"), f("onboarding.feature.copy_curl")],
    [hi("onboarding.feature.foldables"), f("onboarding.feature.hit_test"), hi("onboarding.feature.accessibility_elements"), f("onboarding.feature.pinch"), hi("onboarding.feature.har_export"), f("onboarding.feature.usb_connection"), f("onboarding.feature.inspector")],
    [hi("onboarding.feature.cli"), f("onboarding.feature.device_frame"), f("onboarding.feature.time_zone"), hi("onboarding.feature.stack_traces"), f("onboarding.feature.claude_code"), hi("onboarding.feature.multiple_devices"), f("onboarding.feature.http_requests")],
    [hi("onboarding.feature.mcp"), f("onboarding.feature.captures"), f("onboarding.feature.open_at_login"), hi("onboarding.feature.talkback"), f("onboarding.feature.android_sdk"), hi("onboarding.feature.screen_mirroring"), f("onboarding.feature.text_size")],
    [hi("onboarding.feature.camera"), f("onboarding.feature.app_switcher"), hi("onboarding.feature.wifi_connection"), f("onboarding.feature.pair_qr"), f("onboarding.feature.route_playback"), hi("onboarding.feature.menu_bar"), f("onboarding.feature.jank")],
    [hi("onboarding.feature.scenarios"), f("onboarding.feature.side_button"), hi("onboarding.feature.permissions"), f("onboarding.feature.dark_mode"), f("onboarding.feature.clipboard"), hi("onboarding.feature.location"), f("onboarding.feature.mmkv")],
    [hi("onboarding.feature.drag_install"), f("onboarding.feature.text_input"), f("onboarding.feature.rotor"), f("onboarding.feature.app_size"), f("onboarding.feature.face_id"), hi("onboarding.feature.swipe"), f("onboarding.feature.memory_savings")],
    [hi("onboarding.feature.screen_snapshot"), f("onboarding.feature.webcam"), f("onboarding.feature.invert_colors"), hi("onboarding.feature.deep_links"), f("onboarding.feature.double_tap"), hi("onboarding.feature.ios_simulators"), f("onboarding.feature.macs_nearby")],
    [hi("onboarding.feature.react_native"), f("onboarding.feature.crash_alerts"), hi("onboarding.feature.voiceover"), f("onboarding.feature.cpu"), hi("onboarding.feature.app_installation"), f("onboarding.feature.reduce_motion"), f("onboarding.feature.javascript_console")],
    [hi("onboarding.feature.biometrics_simulation"), f("onboarding.feature.color_filters"), hi("onboarding.feature.physical_devices"), f("onboarding.feature.system_services"), f("onboarding.feature.shake"), f("onboarding.feature.screen_reader")],
    [hi("onboarding.feature.android_emulators"), f("onboarding.feature.permission_reset"), hi("onboarding.feature.iphone_duo"), f("onboarding.feature.multi_touch"), f("onboarding.feature.form_filling"), f("onboarding.feature.anr")],
    [hi("onboarding.feature.picture_in_picture"), f("onboarding.feature.drag"), f("onboarding.feature.platform_report"), hi("onboarding.feature.ai_agents"), f("onboarding.feature.logarchive_export"), f("onboarding.feature.rotate")],
    [hi("onboarding.feature.slim_simulators"), f("onboarding.feature.http_responses"), hi("onboarding.feature.screen_recording"), f("onboarding.feature.element_outlines"), hi("onboarding.feature.network"), f("onboarding.feature.volume_buttons")],
    [hi("onboarding.feature.performance"), f("onboarding.feature.reduce_transparency"), f("onboarding.feature.apps"), f("onboarding.feature.scroll"), hi("onboarding.feature.device_window"), f("onboarding.feature.accessibility_tree")],
    [hi("onboarding.feature.remote_access"), f("onboarding.feature.action_button"), f("onboarding.feature.language_region"), f("onboarding.feature.hang_detection"), hi("onboarding.feature.crash_reports"), f("onboarding.feature.screenshots")],
    [hi("onboarding.feature.accessibility_settings"), f("onboarding.feature.mac_keyboard"), hi("onboarding.feature.app_data"), f("onboarding.feature.traffic_interception"), f("onboarding.feature.fold_poses"), f("onboarding.feature.sqlite")],
    [hi("onboarding.feature.metro_connection"), f("onboarding.feature.multiple_macs"), hi("onboarding.feature.userdefaults"), f("onboarding.feature.touch_indicators"), hi("onboarding.feature.color_blindness_simulation"), f("onboarding.feature.tap")],
]

/// The intro: seventeen rows of feature names and the welcome text. It is a layer of the window, not
/// a page: it stays mounted and moves with `active`, so leaving and coming back are the same motion in
/// reverse. The brand mark is the window's own (`OnboardingRootView`): it travels to the next page's
/// header.
///
/// One 30 pt grid: row n sits at y = 26 + 30 n (22 pt rows, 8 pt apart). The middle group (rows
/// 5...11) is drawn as one layer at half opacity and masked clear behind the welcome text, so no word
/// passes behind it; the mark, title and lead also carry a soft glow of the window's color.
struct OnboardingIntroLayer: View {
    var active: Bool
    @Environment(\.obReduceMotion) private var reduce
    @State private var arrived = false
    /// The rows stop drawing once they are out of sight.
    @State private var parked = false

    /// Points per second, one per row; odd indexes run left to right (reversed). Neighbours run in opposite
    /// directions and differ by 4 pt/s or more, so no two rows lock together.
    static let velocities: [Double] = [26, 32, 22, 30, 24, 30, 24, 34, 26, 32, 22, 34, 28, 22, 34, 26, 30]
    static let topRows = 0..<5
    static let middleRows = 5..<12
    static let bottomRows = 12..<17
    /// Center of the 92 pt brand mark, from the window's top.
    static let markCenterY: CGFloat = 236
    static let rowSpacing: CGFloat = 8
    static let windowWidth: CGFloat = 720
    /// The middle group is clear this far past the lead's edge, then ramps to full over `clearRamp`.
    static let clearMargin: CGFloat = 24
    static let clearRamp: CGFloat = 40
    static let middleOpacity = 0.5
    /// The oval under the mark, title and lead: centered between the mark's top (190) and the lead's
    /// end (≈353), a little wider than the lead.
    static let glowCenterY: CGFloat = 272
    static let glowSize = CGSize(width: 600, height: 280)

    /// Half the width of the cleared column: half of the longer lead (English or pt-BR, measured
    /// from the real text) plus the margin.
    static let clearHalfWidth: CGFloat = {
        let font = NSFont.systemFont(ofSize: 14)
        let widest = ["en", "pt-BR"].map { language -> CGFloat in
            let text = String(localized: LocalizedStringResource("onboarding.intro.lead", locale: Locale(identifier: language)))
            return NSAttributedString(string: text, attributes: [.font: font]).size().width
        }.max() ?? 0
        return (widest / 2).rounded(.up) + clearMargin
    }()

    private var on: Bool { active && arrived }

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: Self.rowSpacing) {
                ForEach(Self.topRows, id: \.self) { row($0) }
                VStack(spacing: Self.rowSpacing) {
                    ForEach(Self.middleRows, id: \.self) { row($0) }
                }
                .opacity(Self.middleOpacity)
                .mask(middleMask)
                ForEach(Self.bottomRows, id: \.self) { row($0) }
            }
            .padding(.top, 26).padding(.bottom, 12)
            // Decoration: VoiceOver reads the welcome, not some hundred passing words.
            .accessibilityHidden(true)
            welcome
        }
        .frame(width: Self.windowWidth, height: 540)
        .allowsHitTesting(false)
        .onAppear { arrived = true }
        .task(id: active) {
            if active { parked = false; return }
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { parked = true }
        }
    }

    /// Fully clear in the central column, full outside it after the ramp (clamped at the window's edge).
    private var middleMask: some View {
        let half = Self.clearHalfWidth, w = Self.windowWidth
        let inner = (w / 2 - half) / w, outer = (w / 2 + half) / w
        let ramp = Self.clearRamp / w
        return LinearGradient(stops: [
            .init(color: .black, location: max(0, inner - ramp)), .init(color: .clear, location: inner),
            .init(color: .clear, location: outer), .init(color: .black, location: min(1, outer + ramp)),
        ], startPoint: .leading, endPoint: .trailing)
    }

    /// The title and lead over one soft oval of the window's color that fades out on every side: the
    /// passing words dim around the mark and the text without a hard edge (per-text shadows drew a
    /// dark rectangle).
    private var welcome: some View {
        let glow = Color(nsColor: .windowBackgroundColor)
        return ZStack(alignment: .top) {
            Rectangle()
                .fill(EllipticalGradient(colors: [glow.opacity(0.7), glow.opacity(0.35), glow.opacity(0)],
                                         center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5))
                .frame(width: Self.glowSize.width, height: Self.glowSize.height)
                .padding(.top, Self.glowCenterY - Self.glowSize.height / 2)
            VStack(spacing: 6) {
                Text("onboarding.intro.title").font(.system(size: 28, weight: .bold))
                Text("onboarding.intro.lead")
                    .font(.system(size: 14)).foregroundStyle(.secondary)
            }
            .padding(.top, Self.markCenterY + 46 + 14).padding(.horizontal, 40)
        }
        .opacity(on ? 1 : 0)
        .offset(y: on ? 0 : (active ? 10 : -8))
        .animation(reduce ? nil : (on ? .easeOut(duration: 0.4).delay(0.2) : .easeIn(duration: 0.18)), value: on)
        .accessibilityHidden(!active)
    }

    private func row(_ r: Int) -> some View {
        let top = r < 8
        // 0 for the rows next to the welcome text, 4 for the outer ones: the inner rows move first.
        let k = Double(abs(r - 8)) / 2
        let left = !active
        // One loop is wider than the window, and the strip holds three, so a row never shows a gap.
        return OnboardingMarqueeRow(
            words: onboardingFeatureRows[r],
            velocity: Self.velocities[r],
            reversed: r % 2 == 1, still: reduce || parked,
            lead: on ? 0 : (left ? 0 : -24)
        )
        .offset(y: left ? (top ? -26 : 26) : 0)
        .opacity(on ? 1 : 0)
        .animation(reduce ? nil : rowAnimation(k), value: on)
    }

    /// Coming in, a row drifts a little and fades in (a long fast slide read as a glitch). Leaving, it gathers speed: the
    /// fade stays behind the movement, so the words are seen going.
    private func rowAnimation(_ k: Double) -> Animation {
        if on { return .easeOut(duration: 0.7).delay(0.08 + 0.04 * k) }
        return .easeIn(duration: 0.3).delay(0.03 * k)
    }
}

/// One row of feature names sliding sideways at a constant speed; edges fade out.
struct OnboardingMarqueeRow: View {
    var words: [OnboardingFeature]
    /// Points per second.
    var velocity: Double
    var reversed: Bool
    var still: Bool
    /// Extra travel along the row's own direction, animated by the caller (arriving, leaving).
    var lead: CGFloat = 0
    @State private var period: CGFloat = 1

    private static let wordSpacing: CGFloat = 26

    var body: some View {
        // The row's size comes from the container, never from the words: in an overlay the long
        // line can't widen the page (it did, and pushed Continue out of the window).
        Color.clear.frame(height: 22)
            .overlay(alignment: .leading) { line.offset(x: reversed ? lead : -lead) }
            .clipped()
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.15),
                                         .init(color: .black, location: 0.85), .init(color: .clear, location: 1)],
                                 startPoint: .leading, endPoint: .trailing))
    }

    private var line: some View {
        // Three loops, the middle one on screen: a full loop of margin on each side for `lead`.
        // Built once, outside the timeline: each frame only moves it. Rebuilding the words every
        // frame kept the main thread at 100% (rows × 3 loops × ~7 texts) and starved the app.
        let strip = HStack(spacing: Self.wordSpacing) {
            set
                .onGeometryChange(for: CGFloat.self) { $0.size.width + Self.wordSpacing } action: { period = max($0, 1) }
            set
            set
        }
        .fixedSize()
        .drawingGroup()
        return TimelineView(.animation(paused: still)) { context in
            let t = still ? 0 : context.date.timeIntervalSinceReferenceDate
            let phase = CGFloat((t * velocity).truncatingRemainder(dividingBy: Double(period)))
            strip.offset(x: reversed ? phase - 2 * period : -phase - period)
                // The scroll is the clock's, never animated: the strip's width arrives (from 1) while the
                // rows' entrance animation runs, and that jump of a whole loop played as a fast scroll that
                // braked every time the window opened.
                .transaction { $0.animation = nil }
        }
    }

    /// The copies are the same, word for word: when the loop wraps, the copy that takes the first's
    /// place looks exactly like it (the old position-based highlight flashed there).
    private var set: some View {
        HStack(spacing: Self.wordSpacing) {
            ForEach(Array(words.enumerated()), id: \.offset) { _, word in
                Text(word.name)
                    .font(.system(size: 17, weight: .semibold))
                    .opacity(word.bright ? 0.95 : 0.28)
                    .fixedSize()
            }
        }
    }
}
