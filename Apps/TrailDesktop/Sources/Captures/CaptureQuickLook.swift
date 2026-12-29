import AppKit
import Quartz

/// The system Quick Look panel for captures, image or video: the raw file, full screen from the
/// panel itself. Arrow keys move between the files it was given.
@MainActor
final class CaptureQuickLook: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = CaptureQuickLook()

    private var urls: [NSURL] = []
    /// What the open panel shows, to tell "toggle off" from "show another".
    private var shown: [String] = []
    /// Bumped per request: a slow framed export never replaces a newer selection.
    private var generation = 0

    private var panel: QLPreviewPanel? { QLPreviewPanel.shared() }

    private static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trail-quicklook", isDirectory: true)

    /// Opens the panel on these captures, or closes it when it already shows exactly them.
    /// `framed` shows an image in its device's frame (the daemon draws it); videos are always raw.
    func toggle(_ captures: [DesktopCapture], framed: Bool, library: CaptureLibrary) {
        guard let panel, !captures.isEmpty else { return }
        let key = Self.key(captures, framed: framed)
        if panel.isVisible, panel.dataSource === self, shown == key {
            generation += 1
            panel.orderOut(nil)
            return
        }
        show(captures, framed: framed, library: library)
    }

    func show(_ captures: [DesktopCapture], framed: Bool, library: CaptureLibrary) {
        guard !captures.isEmpty else { return }
        generation += 1
        let mine = generation
        let key = Self.key(captures, framed: framed)
        Task {
            let files = await Self.files(captures, framed: framed, library: library)
            present(files, key: key, generation: mine)
        }
    }

    func close() {
        generation += 1
        panel?.orderOut(nil)
    }

    private func present(_ files: [URL], key: [String], generation mine: Int) {
        guard mine == generation, !files.isEmpty, let panel else { return }
        urls = files.map { $0 as NSURL }
        shown = key
        panel.dataSource = self
        panel.delegate = self
        if panel.isVisible {
            panel.reloadData()
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    /// Follows the selection while this controller's panel is open; never opens one.
    func update(_ captures: [DesktopCapture], framed: Bool, library: CaptureLibrary) {
        guard let panel, panel.isVisible, panel.dataSource === self else { return }
        // Nothing selected any more: the panel has nothing to follow.
        if captures.isEmpty { close(); return }
        guard shown != Self.key(captures, framed: framed) else { return }
        show(captures, framed: framed, library: library)
    }

    private static func key(_ captures: [DesktopCapture], framed: Bool) -> [String] {
        captures.map { "\($0.id)|\(framed && $0.kind == .image && $0.capture.preview != nil)" }
    }

    private static func files(_ captures: [DesktopCapture], framed: Bool, library: CaptureLibrary) async -> [URL] {
        var files: [URL] = []
        for capture in captures {
            if framed, !capture.isFullPage, capture.kind == .image, capture.capture.preview != nil,
               let png = await library.exportedImage(capture, framed: true) {
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let url = folder.appendingPathComponent("\(capture.id)-framed.png")
                    try png.write(to: url, options: .atomic)
                    files.append(url)
                    continue
                } catch {
                    DesktopLog.runtime.error("Quick Look framed copy not written error=\(error: error)")
                }
            }
            files.append(library.url(for: capture))
        }
        return files
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { urls.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { urls[index] }
    }
}
