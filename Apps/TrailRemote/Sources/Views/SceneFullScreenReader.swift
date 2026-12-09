import SwiftUI
import TrailMirror
import UIKit

/// Reports whether the window scene covers its whole screen. On an iPad, Split View, Slide Over and
/// Stage Manager windows are smaller than the screen; the Picture in Picture window starts only
/// when the scene is fullscreen (`MirrorPictureInPictureRules.sceneAllowsWindow`).
///
/// It reads the scene's coordinate space against its screen's, at every layout of the root view:
/// resizing a window (or entering Split View) lays the view out again, and the call is skipped
/// when the answer did not change.
struct SceneFullScreenReader: UIViewRepresentable {
    let changed: (Bool) -> Void

    func makeUIView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.isUserInteractionEnabled = false
        view.changed = changed
        return view
    }

    func updateUIView(_ view: ReaderView, context: Context) {
        view.changed = changed
        view.report()
    }

    final class ReaderView: UIView {
        var changed: (Bool) -> Void = { _ in }
        private var last: Bool?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        func report() {
            guard let scene = window?.windowScene else { return }
            let sceneSize = scene.coordinateSpace.bounds.size
            let screen = scene.screen.bounds.size
            let full = MirrorPictureInPictureRules.sceneIsFullScreen(
                sceneWidth: sceneSize.width,
                sceneHeight: sceneSize.height,
                screenWidth: screen.width,
                screenHeight: screen.height
            )
            guard full != last else { return }
            last = full
            changed(full)
        }
    }
}
