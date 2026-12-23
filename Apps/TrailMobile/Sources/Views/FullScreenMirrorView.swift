import SwiftUI
import UIKit
import TrailAppUI
import TrailMirror

/// Full Screen (study.md §4.2): the device's screen fills this display 1:1, with nothing of this
/// app or of iOS over it but the Home indicator (iOS defers the bottom edge only while it shows).
/// Edge swipes go to the device first, this client's interface stays put and turning this iPhone
/// or iPad turns the device. Holding five fingers still for about a second
/// leaves, and so does Esc on a hardware keyboard.
///
/// It is an overlay over the window's own content (`FullScreenHost`), not a presented screen: the
/// live video grows out of the mirror's screen and shrinks back into it, with no snapshot of the
/// video (which renders black) and the video layer changing view only while both are on screen.
struct FullScreenMirrorView: View {
    @Environment(MobileStore.self) private var store
    let device: RemoteDevice
    let presenter: FullScreenPresenter
    let presentation: FullScreenPresenter.Presentation

    @State private var showsHint = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Five fingers held recognized: the haptic's trigger.
    @State private var holdCount = 0

    private var workspace: MobileDeviceWorkspace { store.workspace(for: device) }

    var body: some View {
        GeometryReader { proxy in
            let geometry = ScreenGeometry(device: device, pose: workspace.flatPose, stream: workspace.canvasStream?.geometry)
            let window = proxy.frame(in: .global)
            let scale = min(
                window.width / geometry.logicalSize.width,
                window.height / geometry.logicalSize.height
            )
            let size = CGSize(width: geometry.logicalSize.width * scale, height: geometry.logicalSize.height * scale)
            let target = CGRect(
                x: window.midX - size.width / 2,
                y: window.midY - size.height / 2,
                width: size.width,
                height: size.height
            )
            ScreenZoom(
                progress: presenter.progress,
                source: presentation.source,
                sourceCornerRadius: presentation.sourceCornerRadius,
                target: target
            ) { cornerRadius in
                DeviceScreenView(
                    workspace: workspace,
                    geometry: geometry,
                    size: size,
                    // The display's own corners round it.
                    cornerRadius: cornerRadius,
                    acceptsInput: !presenter.isLeaving,
                    onEscape: { presenter.dismiss() }
                )
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .ignoresSafeArea()
        .overlay(alignment: .top) {
            if !presenter.isLeaving {
                if let run = workspace.presence.runningScenario {
                    // The bar alone: its steps would cover the device.
                    ScenarioControlPill(
                        run: run,
                        isStopping: workspace.presence.isStoppingScenario,
                        nudge: workspace.presence.nudgeCount,
                        showsSteps: false,
                        stop: { workspace.presence.stopScenario() }
                    )
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .padding(.top, 56)
                    .padding(.horizontal, 16)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                } else if let watched = workspace.watchedTrailName {
                    AgentControlPill(
                        holder: .otherTrail(named: watched),
                        nudge: workspace.presence.nudgeCount
                    ) {
                        workspace.perform(.surface(.takeOver))
                    }
                    .padding(.top, 56)
                    .padding(.horizontal, 16)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                } else if let agent = workspace.presence.controllingAgent {
                    AgentControlPill(
                        agent: agent,
                        nudge: workspace.presence.nudgeCount
                    ) {
                        workspace.presence.takeOver()
                    }
                    .padding(.top, 56)
                    .padding(.horizontal, 16)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                } else if let toast = workspace.presence.touchToast {
                    CanvasToastView(toast: toast)
                        .id(toast.id)
                        .padding(.top, 60)
                } else if showsHint {
                    CanvasStatusPill {
                        Image(systemName: "hand.draw")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text("mirror.full_screen.leave_hint")
                    }
                    .padding(.top, 60)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                }
            }
        }
        .animation(.smooth, value: workspace.watchedTrailName)
        .animation(.smooth, value: workspace.presence.controllingAgent)
        .animation(.smooth, value: workspace.presence.runningScenario?.id)
        .statusBarHidden()
        // The Home indicator stays: iOS defers the bottom edge only while it shows.
        .defersSystemGestures(on: .all)
        .fiveFingerHold(enabled: !presenter.isLeaving) {
            // The device's touch is cancelled; its fingers stay out until they lift.
            workspace.cancelPointerForGesture()
            holdCount += 1
            presenter.dismiss()
        }
        .mobileHaptic(trigger: holdCount) { _, _ in MobileFeedback.gesture }
        .mobileHaptic(trigger: workspace.presence.touchWarningCount) { _, _ in MobileFeedback.blocked }
        .mobileHaptic(trigger: workspace.presence.nudgeCount) { _, new in new > 0 ? MobileFeedback.blocked : nil }
        .background { PhysicalOrientationReader { turns in workspace.hold(turns: turns) } }
        .background { MobileMirrorVisibility(workspace: workspace) }
        .onAppear {
            InterfaceOrientationLock.lock(.portrait)
            // Inserted on the mirror's screen (progress 0); grows from there.
            withAnimation(FullScreenPresenter.animation) { presenter.progress = 1 }
        }
        .onDisappear {
            InterfaceOrientationLock.lock(.all)
        }
        .task {
            try? await Task.sleep(for: .seconds(3))
            withAnimation(.smooth) { showsHint = false }
        }
    }
}

/// The screen between the mirror (`progress` 0: at `source`, with its corners) and Full Screen
/// (1: at `target`, square). It moves by scale and offset only, so the live video is resized by
/// the layer's transform, frame by frame, never re-laid out; the black behind fades in with it.
private struct ScreenZoom<Content: View>: View, Animatable {
    var progress: Double
    let source: CGRect
    let sourceCornerRadius: CGFloat
    let target: CGRect
    @ViewBuilder let content: (CGFloat) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        if reduceMotion {
            // Reduce Motion: no growing from the mirror's place; the screen fades in at its
            // place in Full Screen and fades out on the way back.
            ZStack {
                Color.black.opacity(progress)
                content(0).opacity(progress)
            }
        } else {
            zoom
        }
    }

    @ViewBuilder
    private var zoom: some View {
        let remaining = 1 - progress
        let startScale = target.width > 0 && source.width > 0 ? source.width / target.width : 1
        let scale = startScale + (1 - startScale) * progress
        ZStack {
            Color.black.opacity(progress)
            content(sourceCornerRadius / startScale * remaining)
                .scaleEffect(scale)
                .offset(
                    x: (source.midX - target.midX) * remaining,
                    y: (source.midY - target.midY) * remaining
                )
        }
    }
}

/// Which device is Full Screen in this window, and how far along the zoom is.
@MainActor
@Observable
final class FullScreenPresenter {
    struct Presentation: Equatable {
        let deviceID: RemoteDevice.ID
        /// The mirror's screen in global coordinates, where Full Screen grows from and returns to.
        var source: CGRect
        var sourceCornerRadius: CGFloat
    }

    static let animation = Animation.smooth(duration: 0.45)

    private(set) var presentation: Presentation?
    /// 0 on the mirror's screen, 1 filling the display.
    var progress: Double = 0
    private(set) var isLeaving = false

    func isPresenting(_ deviceID: RemoteDevice.ID) -> Bool {
        presentation?.deviceID == deviceID
    }

    func present(_ deviceID: RemoteDevice.ID, from source: CGRect, cornerRadius: CGFloat) {
        guard presentation == nil else { return }
        progress = 0
        isLeaving = false
        presentation = Presentation(deviceID: deviceID, source: source, sourceCornerRadius: cornerRadius)
    }

    /// The mirror's screen moved (rotation, window resize) while Full Screen covers it.
    func updateSource(_ deviceID: RemoteDevice.ID, to source: CGRect, cornerRadius: CGFloat) {
        guard presentation?.deviceID == deviceID, source.width > 0 else { return }
        presentation?.source = source
        presentation?.sourceCornerRadius = cornerRadius
    }

    func dismiss() {
        guard presentation != nil, !isLeaving else { return }
        isLeaving = true
        withAnimation(Self.animation) {
            progress = 0
        } completion: { [weak self] in
            guard let self, isLeaving else { return }
            presentation = nil
            isLeaving = false
        }
    }
}

extension EnvironmentValues {
    @Entry var fullScreenPresenter: FullScreenPresenter?
}

/// Hosts Full Screen over a window's whole content (navigation bars included), per window.
struct FullScreenHost: ViewModifier {
    @Environment(MobileStore.self) private var store
    @State private var presenter = FullScreenPresenter()

    func body(content: Content) -> some View {
        content
            .environment(\.fullScreenPresenter, presenter)
            .overlay {
                if let presentation = presenter.presentation, let device = store.device(presentation.deviceID) {
                    FullScreenMirrorView(device: device, presenter: presenter, presentation: presentation)
                }
            }
    }
}

extension View {
    /// Hides the status bar and defers the edge gestures while Full Screen covers this window. The
    /// Home indicator stays: iOS defers the bottom edge only while it shows (tested on an iPhone). A navigation column's hosting controller decides them, so the overlay's own
    /// modifiers never reached it: every column says them.
    func hidesStatusBarInFullScreen() -> some View { modifier(FullScreenStatusBar()) }
}

struct FullScreenStatusBar: ViewModifier {
    /// Whether any window is in Full Screen, for a UIKit window above the app's (the debug button's)
    /// that iOS asks about the status bar too.
    @MainActor static private(set) var isHidden = false
    static let didChange = Notification.Name("TrailMobileFullScreenStatusBarDidChange")

    @Environment(\.fullScreenPresenter) private var presenter

    func body(content: Content) -> some View {
        let hidden = presenter?.presentation != nil
        content
            .statusBarHidden(hidden)
            // The same columns decide the edge gestures: said only by the overlay,
            // the first swipe from an edge took this iPhone Home instead of reaching the device.
            .defersSystemGestures(on: hidden ? .all : [])
            .onChange(of: hidden, initial: true) { _, hidden in
                guard Self.isHidden != hidden else { return }
                Self.isHidden = hidden
                NotificationCenter.default.post(name: Self.didChange, object: nil)
            }
    }
}

// MARK: - Interface orientation

/// The orientations the app's interface may take. Full Screen holds the interface in the
/// device's native portrait so the screen stays 1:1 while the person turns this iPhone or iPad.
@MainActor
enum InterfaceOrientationLock {
    private(set) static var mask: UIInterfaceOrientationMask = .all

    static func lock(_ mask: UIInterfaceOrientationMask) {
        self.mask = mask
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
                print("TrailMobile: interface orientation update failed: \(error)")
            }
        }
    }
}

final class TrailMobileAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Without a playback session the system never starts Picture in Picture on a device.
        MirrorPictureInPicture.prepareAudioSession()
        return true
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { InterfaceOrientationLock.mask }
    }
}

// MARK: - Physical orientation

/// Reports how this iPhone or iPad is physically held, as clockwise quarter turns from portrait,
/// even while the interface is locked. The real client sends it to the device as its
/// `orientation` command (study.md §8 item 3); the mock turns the device's interface with it.
private struct PhysicalOrientationReader: View {
    let turned: (Int) -> Void

    init(_ turned: @escaping (Int) -> Void) {
        self.turned = turned
    }

    var body: some View {
        Color.clear
            .onAppear {
                UIDevice.current.beginGeneratingDeviceOrientationNotifications()
                report(UIDevice.current.orientation)
            }
            .onDisappear { UIDevice.current.endGeneratingDeviceOrientationNotifications() }
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
                report(UIDevice.current.orientation)
            }
    }

    private func report(_ orientation: UIDeviceOrientation) {
        // Face up/down and unknown keep the last hold.
        switch orientation {
        case .portrait: turned(0)
        case .landscapeRight: turned(1)
        case .portraitUpsideDown: turned(2)
        case .landscapeLeft: turned(3)
        default: break
        }
    }
}
