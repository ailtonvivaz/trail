import AppKit
import SwiftUI
import TrailMirror

/// Mounted on the device canvas, common to the 2D and 3D mirrors and detached windows.
struct MirrorWindowVisibility: NSViewRepresentable {
    let stream: MirrorStreamSession
    /// Why the mirror is out of view inside its window, which the window itself cannot tell.
    var hidden: MirrorHiddenReason?
    /// What this view needs at most, in pictures per second; nil is every picture.
    var maximumFramesPerSecond: Int?

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.observe(stream, hidden: hidden, maximumFramesPerSecond: maximumFramesPerSecond)
    }

    static func dismantleNSView(_ view: Probe, coordinator: Void) {
        view.observe(nil)
    }

    final class Probe: NSView {
        private let surface = UUID()
        private weak var stream: MirrorStreamSession?
        private var hiddenInWindow: MirrorHiddenReason?
        private var maximumFramesPerSecond: Int?
        private weak var closingWindow: NSWindow?
        private var refreshTask: Task<Void, Never>?
        private var settleTask: Task<Void, Never>?
        private var lastCompositedSize: CGSize?
        private var settleAttempts = 0
        private static let maxSettleAttempts = 20
        /// Looks taken after every real event even when the size has not changed yet: entering the
        /// strip from another app posts occluded → visible while the composited size is still full,
        /// and the shrink that follows posts nothing.
        private static let minSettleAttempts = 6

        func observe(
            _ stream: MirrorStreamSession?, hidden: MirrorHiddenReason? = nil, maximumFramesPerSecond: Int? = nil
        ) {
            let demandChanged = hiddenInWindow != hidden || self.maximumFramesPerSecond != maximumFramesPerSecond
            hiddenInWindow = hidden
            self.maximumFramesPerSecond = maximumFramesPerSecond
            if stream == nil || self.stream !== stream {
                self.stream?.updateVisibility(of: surface, hidden: .surfaceRemoved)
                self.stream = stream
                observeWindow()
                scheduleRefresh()
            } else if demandChanged {
                // The window did not change, so there is no animation of it to wait for.
                scheduleRefresh(fromEvent: false)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            closingWindow = nil
            observeWindow()
            scheduleRefresh()
        }

        override func viewDidHide() {
            super.viewDidHide()
            scheduleRefresh()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            scheduleRefresh()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        private func observeWindow() {
            let center = NotificationCenter.default
            let workspaceCenter = NSWorkspace.shared.notificationCenter
            center.removeObserver(self)
            workspaceCenter.removeObserver(self)
            guard stream != nil, let window else { return }
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                         NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification,
                         NSWindow.didMoveNotification, NSWindow.didResignMainNotification,
                         NSWindow.didBecomeMainNotification] {
                center.addObserver(self, selector: #selector(visibilityChanged(_:)), name: name, object: window)
            }
            for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                center.addObserver(self, selector: #selector(visibilityChanged(_:)), name: name, object: nil)
            }
            workspaceCenter.addObserver(
                self, selector: #selector(visibilityChanged(_:)),
                name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
            )
        }

        @objc private func visibilityChanged(_ notification: Notification) {
            if notification.name == NSWindow.willCloseNotification {
                closingWindow = window
            } else if let window, closingWindow === window, window.isVisible,
                      window.occlusionState.contains(.visible) {
                // The same window came back after closing (the main window reopens as itself): it
                // is on screen again, so the close no longer counts.
                closingWindow = nil
            }
            scheduleRefresh()
        }

        private func scheduleRefresh(fromEvent: Bool = true) {
            if fromEvent { settleAttempts = 0 }
            guard refreshTask == nil else { return }
            // AppKit and SwiftUI finish mounting or updating the view before it changes model state.
            refreshTask = Task { [weak self] in
                guard let self else { return }
                refreshTask = nil
                stream?.updateVisibility(
                    of: surface, hidden: hiddenReason, maximumFramesPerSecond: maximumFramesPerSecond
                )
                settleIfCompositedSizeChanged()
            }
        }

        /// Stage Manager animates the window into or out of its strip and posts no event when the
        /// animation ends (leaving the strip posts none at all). So after an evaluation that saw the
        /// composited size change, or a thumbnail in an app that is active, look again shortly after;
        /// every real event gets at least `minSettleAttempts` looks (~1.8 s) to cover the animation.
        /// Bounded (6 s) and reset by every real event; it is not a poll of steady state.
        private func settleIfCompositedSizeChanged() {
            let size = window.flatMap { compositedBounds(of: $0) }?.size
            let changed = size != lastCompositedSize
            lastCompositedSize = size
            let stillThumbnail = NSApp.isActive && window.map(isShownAsThumbnail) == true
            let settling = changed || stillThumbnail || settleAttempts < Self.minSettleAttempts
            guard settling, settleAttempts < Self.maxSettleAttempts else { return }
            settleAttempts += 1
            settleTask?.cancel()
            settleTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(300))
                } catch {
                    DesktopLog.runtime.debug("Mirror visibility settle check cancelled \(error: error)")
                    return
                }
                self?.scheduleRefresh(fromEvent: false)
            }
        }

        private var hiddenReason: MirrorHiddenReason? {
            guard let window, !isHiddenOrHasHiddenAncestor else { return .surfaceRemoved }
            if let hiddenInWindow { return hiddenInWindow }
            if NSApp.isHidden { return .appHidden }
            if window.isMiniaturized { return .windowMinimized }
            if closingWindow === window || !window.isVisible { return .windowHidden }
            if !window.isOnActiveSpace { return .otherSpace }
            if !window.occlusionState.contains(.visible) { return .windowOccluded }
            if isShownAsThumbnail(window) { return .stageManagerStrip }
            return nil
        }

        /// Stage Manager keeps a stripped window "visible" for AppKit (same frame, same occlusion);
        /// only the WindowServer's composited bounds shrink to the thumbnail.
        private func isShownAsThumbnail(_ window: NSWindow) -> Bool {
            guard let composited = compositedBounds(of: window) else { return false }
            let frame = window.frame
            return composited.width < frame.width * 0.5 && composited.height < frame.height * 0.5
        }

        private func compositedBounds(of window: NSWindow) -> CGRect? {
            let number = CGWindowID(window.windowNumber)
            guard number != 0,
                  let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], number) as? [[String: Any]],
                  let bounds = info.first?[kCGWindowBounds as String] as? [String: Any]
            else { return nil }
            return CGRect(dictionaryRepresentation: bounds as CFDictionary)
        }
    }
}
