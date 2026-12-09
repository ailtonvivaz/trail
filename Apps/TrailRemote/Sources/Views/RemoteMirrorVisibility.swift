import SwiftUI
import TrailMirror
import UIKit

/// Reads the actual mirror's UIKit hierarchy. In a compact split view the selected device
/// can stay selected behind the list, and SwiftUI can call onDisappear during a detail swap.
struct RemoteMirrorVisibility: UIViewControllerRepresentable {
    @Environment(\.scenePhase) private var scenePhase
    let workspace: RemoteDeviceWorkspace

    func makeUIViewController(context: Context) -> Probe { Probe() }

    func updateUIViewController(_ probe: Probe, context: Context) {
        probe.observe(workspace, sceneActive: scenePhase == .active)
    }

    static func dismantleUIViewController(_ probe: Probe, coordinator: Void) {
        probe.observe(nil, sceneActive: false)
    }

    final class Probe: UIViewController {
        private let surface = UUID()
        private weak var workspace: RemoteDeviceWorkspace?
        private var sceneActive = false
        private var appeared = false
        private var refreshTask: Task<Void, Never>?

        override func loadView() {
            let view = WindowView()
            view.isUserInteractionEnabled = false
            view.windowChanged = { [weak self] in self?.scheduleRefresh() }
            self.view = view
        }

        func observe(_ workspace: RemoteDeviceWorkspace?, sceneActive: Bool) {
            if self.workspace !== workspace {
                self.workspace?.updateMirrorVisibility(surface, hidden: .surfaceRemoved)
                self.workspace = workspace
            }
            self.sceneActive = sceneActive
            scheduleRefresh()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            appeared = true
            scheduleRefresh()
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            appeared = false
            scheduleRefresh()
        }

        private func scheduleRefresh() {
            guard refreshTask == nil else { return }
            refreshTask = Task { [weak self] in
                guard let self else { return }
                refreshTask = nil
                let hidden: MirrorHiddenReason? = if !appeared || viewIfLoaded?.window == nil {
                    .surfaceRemoved
                } else if !sceneActive {
                    .sceneInactive
                } else {
                    nil
                }
                workspace?.updateMirrorVisibility(surface, hidden: hidden)
            }
        }
    }

    private final class WindowView: UIView {
        var windowChanged: (() -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            windowChanged?()
        }
    }
}
