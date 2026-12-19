import AppKit
import SwiftUI
import TrailClient
import TrailMedia

/// A video's big preview: the same live player as the detail column (frame, background, touches as
/// chosen there), in a window that resizes and goes full screen. No export first.
@MainActor
enum VideoPreviewWindows {
    private static var windows: [String: NSWindow] = [:]

    /// Opens the video's window with the look chosen now, or closes it when already open.
    static func toggle(
        _ video: DesktopCapture, framed: Bool, style: CaptureStyle, playback: CaptureExportMode, library: CaptureLibrary
    ) {
        if let window = windows[video.id] {
            window.close()
            return
        }
        let host = NSHostingController(rootView:
            VideoPreview(
                library: library, video: video, framed: framed, style: style, playback: playback, maximumHeight: .infinity
            )
                .padding(20)
                .frame(minWidth: 420, maxWidth: .infinity, minHeight: 420, maxHeight: .infinity)
        )
        host.sizingOptions = []
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.title = video.title
        window.isReleasedWhenClosed = false
        windows[video.id] = window
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated { _ = windows.removeValue(forKey: video.id) }
        }
        window.makeKeyAndOrderFront(nil)
        window.setContentSize(NSSize(width: 900, height: 900))
        window.center()
    }
}
