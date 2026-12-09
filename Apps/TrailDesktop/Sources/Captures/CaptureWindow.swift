import AppKit
import SwiftUI
import TrailClient

/// A `.trailcapture` opened on its own (Finder, `open`, a drop on the Dock icon): one window per
/// package with the same preview, facts and export the Captures window shows, without a device.
@MainActor
final class CaptureWindows {
    private let library: CaptureLibrary
    private var windows: [URL: NSWindow] = [:]

    init(library: CaptureLibrary) {
        self.library = library
    }

    static func isCapture(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension == "trailcapture"
    }

    /// Brings the package's window forward, opening it once.
    func open(_ url: URL) {
        let key = url.standardizedFileURL
        if let window = windows[key] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        NSDocumentController.shared.noteNewRecentDocumentURL(key)
        let host = NSHostingController(rootView: CaptureViewer(url: key, library: library))
        host.sceneBridgingOptions = [.toolbars, .title]
        // The window keeps the size it opens at; the view only sets how small it may get.
        host.sizingOptions = []
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.representedURL = key
        window.contentMinSize = NSSize(width: 480, height: 520)
        window.isReleasedWhenClosed = false
        windows[key] = window
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.windows.removeValue(forKey: key) }
        }
        window.makeKeyAndOrderFront(nil)
        // Sized once on screen, in the same turn: before, the hosted view collapses it to the
        // loading view's size.
        window.setContentSize(NSSize(width: 560, height: 860))
        window.center()
    }
}

/// One package: loading, refused (a newer format, not a package), or the capture's detail with
/// what a file from elsewhere can do (add it to the gallery) or one already there (show it).
struct CaptureViewer: View {
    let url: URL
    let library: CaptureLibrary

    @State private var capture: DesktopCapture?
    @State private var failure: PresentationError?
    @State private var adding = false
    /// A package from elsewhere now in the gallery (just added, or already held under its id).
    @State private var added = false
    @State private var withFrame = true

    var body: some View {
        Group {
            if let capture {
                detail(capture)
            } else if let failure {
                ContentUnavailableView {
                    Label("captures.window.failed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure.localizationKey)
                }
            } else {
                ProgressView { Text("captures.window.loading") }
            }
        }
        // Unbounded: SwiftUI clamps the window to the content's maximum size as it lays out.
        .frame(minWidth: 480, maxWidth: .infinity, minHeight: 520, maxHeight: .infinity)
        .navigationTitle(capture?.capture.name ?? url.deletingPathExtension().lastPathComponent)
        .navigationSubtitle(capture.map { Text($0.date.formatted(date: .abbreviated, time: .shortened)) } ?? Text(verbatim: ""))
        .task(id: url) { await load() }
    }

    @ViewBuilder
    private func detail(_ capture: DesktopCapture) -> some View {
        Group {
            if capture.kind == .video {
                VideoDetail(library: library, capture: capture, quickLookRequest: .constant(0))
            } else {
                CaptureDetail(library: library, captures: [capture], withFrame: $withFrame) { _ in }
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                if capture.inGallery || added {
                    Button("captures.window.show", systemImage: "photo.on.rectangle") {
                        library.show(capture)
                    }
                } else {
                    Button("captures.window.add", systemImage: "plus.rectangle.on.rectangle") {
                        Task { await add(capture) }
                    }
                    .disabled(adding)
                }
            }
        }
    }

    private func load() async {
        do {
            capture = try await library.open(url)
            failure = nil
        } catch {
            DesktopLog.runtime.error("Capture package not opened error=\(error: error)")
            failure = PresentationError.map(error)
        }
    }

    /// Copies the package into the gallery and opens it there.
    private func add(_ capture: DesktopCapture) async {
        adding = true
        defer { adding = false }
        do {
            let imported = try await library.addToGallery(capture)
            DesktopLog.runtime.info("Capture added to the gallery imported=\(imported, privacy: .public)")
            added = true
            library.show(capture)
        } catch {
            DesktopLog.runtime.error("Capture not added to the gallery error=\(error: error)")
            failure = PresentationError.map(error)
            self.capture = nil
        }
    }
}
