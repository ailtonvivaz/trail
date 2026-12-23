#if DEBUG
import SwiftUI
import TrailMirror

/// Debug-only: the mock's States from anywhere in the app, in a button that floats over every
/// screen and can be dragged out of the way. Its place is kept between launches. The capture
/// script hides it (`-TrailRemoteHideDebugButton YES`).
struct DebugFloatingButton: View {
    @Environment(RemoteStore.self) private var store
    @AppStorage("debugButtonX") private var x = 0.92
    @AppStorage("debugButtonY") private var y = 0.82
    @AppStorage(RemoteFoldTouchRouter.showsEdgeBandKey) private var showsFoldEdgeBand = false
    @GestureState private var drag: CGSize = .zero

    var body: some View {
        if !UserDefaults.standard.bool(forKey: "TrailRemoteHideDebugButton") {
            GeometryReader { proxy in
                HStack(spacing: 8) {
                    if showsPairingStepper { pairingStepper }
                    menu
                }
                // Where the controls are, for their window to take touches only there.
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { DebugButtonArea.frame = $0 }
                .position(
                    x: proxy.size.width * x + drag.width,
                    y: proxy.size.height * y + drag.height
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 8)
                        .updating($drag) { value, state, _ in state = value.translation }
                        .onEnded { value in
                            x = min(max((proxy.size.width * x + value.translation.width) / proxy.size.width, 0.05), 0.95)
                            y = min(max((proxy.size.height * y + value.translation.height) / proxy.size.height, 0.05), 0.95)
                        }
                )
            }
        }
    }

    /// The pairing sheet is up with sample data: its steps can be walked back and forth.
    private var showsPairingStepper: Bool {
        store.isSample && (store.addingMac || store.pairing.isInFlight)
    }

    private var pairingStepper: some View {
        HStack(spacing: 4) {
            Button { store.debugStepPairing(by: -1) } label: {
                Label { Text(verbatim: "Previous Step") } icon: { Image(systemName: "chevron.left") }
            }
            Text(verbatim: store.debugPairingStepLabel)
                .font(.caption.monospacedDigit())
                .frame(minWidth: 36)
            Button { store.debugStepPairing(by: 1) } label: {
                Label { Text(verbatim: "Next Step") } icon: { Image(systemName: "chevron.right") }
            }
        }
        .labelStyle(.iconOnly)
        .padding(.horizontal, 8)
        .frame(height: 48)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private var menu: some View {
            Menu {
                // The way out of every scenario: the real app, with the Macs paired.
                Button {
                    store.leaveScenario()
                } label: {
                    if store.scenario == nil {
                        Label { Text(verbatim: "Real App (No Scenario)") } icon: { Image(systemName: "checkmark") }
                    } else {
                        Text(verbatim: "Real App (No Scenario)")
                    }
                }
                // Walks the pairing sheet's steps with the arrows beside this button.
                Button {
                    store.debugStepPairing(by: 1)
                } label: {
                    Label { Text(verbatim: "Pairing Steps") } icon: { Image(systemName: "rectangle.portrait.on.rectangle.portrait") }
                }
                // Draws, over a foldable's 3D mirror, where a finger touches the device and where it
                // turns the model (`RemoteFoldTouchRouter.edgeBand`).
                Toggle(isOn: $showsFoldEdgeBand) {
                    Label { Text(verbatim: "Show Fold Touch Area") } icon: { Image(systemName: "hand.draw") }
                }
                Divider()
                ForEach(RemoteStore.Scenario.allCases) { scenario in
                    Button {
                        store.apply(scenario)
                    } label: {
                        if store.scenario == scenario {
                            Label { Text(verbatim: scenario.title) } icon: { Image(systemName: "checkmark") }
                        } else {
                            Text(verbatim: scenario.title)
                        }
                    }
                }
            } label: {
                Image(systemName: "ladybug")
                    .font(.title3)
                    .frame(width: 48, height: 48)
                    .contentShape(.circle)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel(Text(verbatim: "States"))
    }
}
#endif

#if DEBUG
import UIKit

extension View {
    /// Debug-only: the floating States button in a window of its own above every sheet of the
    /// scene, so it stays reachable over pairing and Settings too.
    func debugFloatingButtonWindow(store: RemoteStore) -> some View {
        background(DebugWindowInstaller(store: store))
    }
}

private struct DebugWindowInstaller: UIViewRepresentable {
    let store: RemoteStore

    func makeUIView(context: Context) -> InstallerView { InstallerView(store: store) }
    func updateUIView(_ view: InstallerView, context: Context) {}

    final class InstallerView: UIView {
        let store: RemoteStore
        private var window_: PassthroughWindow?

        init(store: RemoteStore) {
            self.store = store
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window_ == nil, let scene = window?.windowScene else { return }
            let overlay = PassthroughWindow(windowScene: scene)
            let host = DebugHostingController(rootView: AnyView(DebugFloatingButton().environment(store)))
            host.view.backgroundColor = .clear
            overlay.rootViewController = host
            overlay.windowLevel = .alert + 1
            overlay.isHidden = false
            window_ = overlay
        }
    }
}

/// The debug window sits above the app's, so iOS asks it about the status bar: it follows Full
/// Screen (`FullScreenStatusBar.isHidden`), or the bar stayed over the mirror.
private final class DebugHostingController: UIHostingController<AnyView> {
    private var observer: NSObjectProtocol?

    override var prefersStatusBarHidden: Bool { FullScreenStatusBar.isHidden }
    /// The edge gestures and the Home indicator too: as the topmost window, iOS asks this one.
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { FullScreenStatusBar.isHidden ? .all : [] }
    override var prefersHomeIndicatorAutoHidden: Bool { false }
    /// UIHostingController hands these questions to a child of its own; this controller answers them.
    override var childForScreenEdgesDeferringSystemGestures: UIViewController? { nil }
    override var childForHomeIndicatorAutoHidden: UIViewController? { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        observer = NotificationCenter.default.addObserver(
            forName: FullScreenStatusBar.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.setNeedsStatusBarAppearanceUpdate()
                self?.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
                self?.setNeedsUpdateOfHomeIndicatorAutoHidden()
            }
        }
    }
}

/// Where the floating button is in its window, as the button last laid out.
@MainActor
enum DebugButtonArea {
    static var frame: CGRect = .null
}

/// Lets every touch through except the ones on the button, or on what UIKit presents from it (the
/// open menu). SwiftUI draws the button inside the root view, so the button says where it is.
/// While the menu is open (UIKit adds it beside the root view) the window keeps every touch, so a
/// tap outside the menu closes it instead of reaching the app.
private final class PassthroughWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let hit = super.hitTest(point, with: event) else { return nil }
        if let root = rootViewController?.view, hit === root || hit.isDescendant(of: root) {
            return menuIsOpen || DebugButtonArea.frame.contains(point) ? hit : nil
        }
        return hit
    }

    /// UIKit's open menu: its container view somewhere in this window (never the root view's own
    /// transition view, which is always there).
    private var menuIsOpen: Bool {
        var queue: [UIView] = subviews
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if !view.isHidden, String(describing: type(of: view)).contains("ContextMenuContainer") { return true }
            if view === rootViewController?.view { continue }
            queue.append(contentsOf: view.subviews)
        }
        return false
    }
}
#endif
