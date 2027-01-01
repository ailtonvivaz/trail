import AppKit
import Foundation
import ImageIO
import Observation
import SwiftUI
import TrailAppUI
import TrailClient
import TrailMedia

/// A Capture as the window shows it: the daemon's record with the names it is shown under.
struct DesktopCapture: Identifiable, Hashable, Sendable {
    let capture: Capture
    /// The app when it is known, else the device.
    let title: String
    let deviceName: String
    let applicationName: String?
    /// A package in the gallery; else one opened from elsewhere, read where it lies.
    var inGallery = true

    /// How the daemon finds it: by id in the gallery, else by path.
    var reference: CaptureReference { inGallery ? .id(capture.captureID) : .path(capture.path) }
    var packageURL: URL { URL(fileURLWithPath: capture.path, isDirectory: true) }

    var id: String { capture.captureID }
    var deviceID: String { capture.deviceID ?? "" }
    var date: Date { capture.createdAt }
    var kind: CaptureKind { capture.kind }
    var isFullPage: Bool { capture.image?.isFullPage == true }
    var pageLimit: LocalizedStringResource? {
        switch capture.image?.pageStop {
        case "maxPages": "captures.page.limit"
        case "timeout": "captures.page.timeout"
        case "size": "captures.page.size"
        default: nil
        }
    }
    var pixelWidth: Int { capture.image?.width ?? 0 }
    var pixelHeight: Int { capture.image?.height ?? 0 }
    /// The device as it was held (`DevicePhysicalOrientation` raw value), when known.
    var orientation: String? { capture.image?.geometry.devicePhysicalOrientation?.rawValue }

    /// The name a copy gets: the Capture's own ("Example App – iPhone 17 Pro.png"), never a date.
    var fileName: String {
        capture.name + (kind == .image ? ".png" : ".mp4")
    }
}

/// What the canvas toast shows: a capture, or an image capture still on its way with the mirror's picture of the
/// screen as its thumbnail (ios-shot-speed S1). `id` stays the same when the capture arrives, so the toast does not
/// leave and come back.
struct CaptureToast {
    let id = UUID()
    let deviceID: String
    var capture: DesktopCapture?
    /// The mirror's picture taken at the click, shown until the capture's own thumbnail is there.
    var preview: NSImage?

    init(deviceID: String, preview: NSImage) {
        self.deviceID = deviceID
        self.preview = preview
    }

    init(capture: DesktopCapture) {
        deviceID = capture.deviceID
        self.capture = capture
    }
}

/// A gallery on screen that can answer `CaptureLibrary.focusedID`.
enum GallerySurface {
    case mainWindow
    case captureWindow
}

/// The gallery the daemon keeps, as the window shows it: every image and video, newest first,
/// and the video recording on each device. Capturing, recording, exporting and deleting all go
/// through the daemon, so the CLI and MCP see and do the same. Taking an image copies it, as
/// macOS's own screenshots do; the canvas announces the latest, image or video, in a toast.
@MainActor
@Observable
final class CaptureLibrary {
    private(set) var images: [DesktopCapture] = []
    private(set) var videos: [DesktopCapture] = []
    /// The video recording on each device, by device id.
    private(set) var recording: [String: String] = [:]
    private(set) var exports: [String: CaptureExportAttempt] = [:]
    private(set) var lastError: String?
    /// What the canvas toast announces; cleared when it leaves.
    private(set) var toast: CaptureToast?
    private(set) var scans: [PageScan] = []
    /// The Capture the surface named by `focusSurface` should select when it opens or comes forward.
    var focusedID: String?
    /// Which gallery answers `focusedID`: with the main window's and the Captures window's both
    /// mounted, only the one asked consumes the one-shot request.
    private(set) var focusSurface = GallerySurface.mainWindow

    /// Set by the window controller: brings the Captures window forward.
    @ObservationIgnored var presentWindow: () -> Void = {}
    /// Set by the app state: brings the main window forward on the Captures destination.
    @ObservationIgnored var presentInMainWindow: () -> Void = {}
    /// Set by the app: the 3D view the mirror shows of a device now, if it shows one.
    @ObservationIgnored var currentView: (String) -> FoldPose? = { _ in nil }
    /// Set by the app: a device's name.
    @ObservationIgnored var deviceName: (String) -> String? = { _ in nil }
    /// Set by the app: asked before a video recording starts; false means the person cancelled the
    /// Recording sound reminder and nothing starts.
    @ObservationIgnored var confirmSound: (String) async -> Bool = { _ in true }
    /// Set by the app: the application selected on a device, which its Captures are of.
    @ObservationIgnored var selectedApplication: (String) -> String? = { _ in nil }

    private static let applicationNamesKey = "captures.applicationNames"

    @ObservationIgnored private let service: (any DesktopCaptureServicing)?
    @ObservationIgnored private var all: [Capture] = []
    @ObservationIgnored private var applicationNames: [String: String]
    private var applicationIcons: [String: DesktopApplicationIcon] = [:]
    @ObservationIgnored private var recentIcons: [String] = []
    @ObservationIgnored private let pictures = NSCache<NSString, NSImage>()
    /// The clipboard as an image capture left it, so its framed picture replaces only that copy.
    @ObservationIgnored private var copied: (id: String, changeCount: Int)?
    /// 3D views drawn since the last send, with when, by device.
    @ObservationIgnored private var pendingViews: [(deviceID: String, at: ContinuousClock.Instant, pose: FoldPose)] = []
    @ObservationIgnored private var viewSender: Task<Void, Never>?
    @ObservationIgnored private var previewWatch: Task<Void, Never>?
    @ObservationIgnored private var follow: Task<Void, Never>?
    @ObservationIgnored private var artFollow: Task<Void, Never>?
    /// The hardware profiles whose shell art the daemon downloaded (`deviceArt`): a video of an
    /// Android fold whose art was missing can draw its 3D once the profile appears here.
    private(set) var downloadedDeviceArt: Set<String> = []

    init(service: (any DesktopCaptureServicing)?) {
        self.service = service
        applicationNames = UserDefaults.standard.dictionary(forKey: Self.applicationNamesKey) as? [String: String] ?? [:]
        #if DEBUG
        // Verification hook: another process posts a Capture id and a file name; it exports as
        // the window would (framed, default look) into `verifyFolder` only, never a path the
        // message names, and the log says how it went.
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("app.vivaz.trail.desktop.captures.export"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let id = notification.object as? String else { return }
            let parts = id.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return }
            MainActor.assumeIsolated {
                Task { await self?.verifyExport(captureID: parts[0], name: parts[1]) }
            }
        }
        #endif
    }

    #if DEBUG
    static let verifyFolder = FileManager.default.temporaryDirectory.appendingPathComponent("TrailCaptureVerify", isDirectory: true)

    private func verifyExport(captureID: String, name: String) async {
        guard !name.isEmpty, !name.contains("/"), !name.hasPrefix("."),
              name.hasSuffix(".mp4") || name.hasSuffix(".png")
        else {
            DesktopLog.runtime.info("Capture verify export: refused file name")
            return
        }
        do {
            try FileManager.default.createDirectory(at: Self.verifyFolder, withIntermediateDirectories: true)
        } catch {
            DesktopLog.runtime.info("Capture verify export: no folder error=\(error: error)")
            return
        }
        await refresh()
        guard let capture = (images + videos).first(where: { $0.id == captureID }) else {
            DesktopLog.runtime.info("Capture verify export: no capture \(captureID, privacy: .id)")
            return
        }
        let started = ContinuousClock.now
        await export(capture, options: CaptureExportOptions(), to: Self.verifyFolder.appendingPathComponent(name), reveal: false)
        DesktopLog.runtime.info(
            "Capture verify export done capture=\(captureID, privacy: .id) ms=\(Int(started.duration(to: .now) / .milliseconds(1)), privacy: .public) error=\(self.lastError ?? "none", privacy: .private)"
        )
    }
    #endif

    var isAvailable: Bool { service != nil }

    // MARK: Gallery

    /// Follows the daemon's `captures` observation for the app's life: a Capture saved, a video
    /// started or stopped, an import or a delete by any client (the CLI, the MCP) shows here.
    func startFollowing() {
        guard follow == nil, let service else { return }
        follow = Task { [weak self] in
            do {
                for try await observed in await service.observeCaptures() {
                    guard let self else { return }
                    guard case let .value(gallery) = observed else {
                        self.scans = []
                        continue
                    }
                    self.scans = gallery.scans
                    let captures = gallery.captures
                    guard self.all != captures else { continue }
                    self.all = captures
                    for capture in captures where self.exports[capture.id] != nil {
                        self.exports[capture.id]?.receive(capture)
                    }
                    self.publish()
                }
            } catch is CancellationError {
                DesktopLog.runtime.debug("Captures follow cancelled")
            } catch {
                DesktopLog.runtime.debug("Captures follow ended error=\(error: error)")
            }
            self?.scans = []
            self?.follow = nil
        }
    }

    /// Follows the daemon's `deviceArt` observation for the app's life.
    func startFollowingDeviceArt() {
        guard artFollow == nil, let service else { return }
        artFollow = Task { [weak self] in
            do {
                for try await observed in await service.observeDeviceArt() {
                    guard case let .value(art) = observed else { continue }
                    guard let self else { return }
                    self.downloadedDeviceArt = Set(art.profiles)
                }
            } catch is CancellationError {
                DesktopLog.runtime.debug("Device art follow cancelled")
            } catch {
                DesktopLog.runtime.debug("Device art follow ended error=\(error: error)")
            }
            self?.artFollow = nil
        }
    }

    func refresh() async {
        guard let service else { return }
        do {
            all = try await service.captures()
            publish()
        } catch {
            DesktopLog.runtime.debug("Captures could not be listed error=\(error: error)")
        }
    }

    /// The model a foldable's video is drawn with in 3D (from the daemon); nil when there is none.
    func foldModel(for capture: DesktopCapture) async -> URL? {
        await service?.foldModel(forCaptureOf: capture.deviceID)
    }

    /// Whether the capture's foldable can be drawn on its 3D model: the one the daemon serves, or,
    /// for an Android fold whose device the daemon cannot answer for now, its skin on this Mac.
    func canDrawFold(_ capture: DesktopCapture) async -> Bool {
        guard let model = capture.capture.foldModel else { return false }
        if await foldModel(for: capture) != nil { return true }
        return model.servedFormat == .usdz ? false : await CaptureExporter.canDrawFold(model)
    }

    /// A `.trailcapture` package as the daemon reads it, wherever it lies: one in the gallery is
    /// the gallery's.
    func open(_ url: URL) async throws -> DesktopCapture {
        guard let service else {
            throw TrailClientError(code: .daemonUnavailable, message: "The daemon is not available.")
        }
        let capture = try await service.readCapture(path: url.standardizedFileURL.path)
        await refresh()
        var shown = present(capture)
        shown.inGallery = all.contains { $0.captureID == capture.captureID && $0.path == capture.path }
        return shown
    }

    /// Copies a package into the gallery; false when the gallery already held it.
    func addToGallery(_ capture: DesktopCapture) async throws -> Bool {
        guard let service else {
            throw TrailClientError(code: .daemonUnavailable, message: "The daemon is not available.")
        }
        let result = try await service.importCapture(path: capture.capture.path)
        await refresh()
        return result.imported
    }

    func knownApplicationName(_ applicationID: String) -> String? { applicationNames[applicationID] }
    func icon(for applicationID: String) -> DesktopApplicationIcon? { applicationIcons[applicationID] }

    /// Keep the most recent artwork available even after the app has been discarded.
    func rememberIcon(_ icon: DesktopApplicationIcon, for applicationID: String) {
        recentIcons.removeAll { $0 == applicationID }
        recentIcons.append(applicationID)
        applicationIcons[applicationID] = icon
        while recentIcons.count > 64 || applicationIcons.values.reduce(0, { $0 + $1.data.count }) > 16 * 1_024 * 1_024 {
            applicationIcons.removeValue(forKey: recentIcons.removeFirst())
        }
    }

    /// Names shown for the apps captured, kept across launches.
    func rememberApplications(_ applications: [DesktopApplication]) {
        var changed = false
        for application in applications where applicationNames[application.id] != application.name {
            applicationNames[application.id] = application.name
            changed = true
        }
        guard changed else { return }
        UserDefaults.standard.set(applicationNames, forKey: Self.applicationNamesKey)
        publish()
    }

    private func publish() {
        let shown = all.map(present)
        images = shown.filter { $0.kind == .image }
        videos = shown.filter { $0.kind == .video }
        recording = Dictionary(
            all.filter { $0.kind == .video && $0.phase == .recording }.compactMap { capture in capture.deviceID.map { ($0, capture.captureID) } },
            uniquingKeysWith: { first, _ in first }
        )
        if let shown = toast?.capture, let current = (images + videos).first(where: { $0.id == shown.id }) {
            toast?.capture = current
        }
    }

    private func present(_ capture: Capture) -> DesktopCapture {
        let device = capture.deviceID.flatMap(deviceName) ?? capture.deviceName ?? capture.deviceID ?? "—"
        let application = capture.applicationID.map { id in
            if let name = capture.applicationName, name != id { return name }
            return applicationNames[id] ?? id
        } ?? capture.applicationName
        return DesktopCapture(
            capture: capture,
            title: application ?? device,
            deviceName: device,
            applicationName: application
        )
    }

    private func replace(_ capture: Capture) {
        if let index = all.firstIndex(where: { $0.captureID == capture.captureID }) {
            all[index] = capture
        } else {
            all.insert(capture, at: 0)
        }
        publish()
    }

    /// Opens Captures with `capture` selected: the main window's sidebar destination.
    func show(_ capture: DesktopCapture?) {
        focusedID = capture?.id
        focusSurface = .mainWindow
        presentInMainWindow()
    }

    /// Opens the separate Captures window with `capture` selected (Open in New Window).
    func showInWindow(_ capture: DesktopCapture?) {
        focusedID = capture?.id
        focusSurface = .captureWindow
        presentWindow()
    }

    func dismissToast() {
        toast = nil
    }

    /// The saved capture of `deviceID` as the canvas's toast (`CanvasToast`): its thumbnail, or the mirror's
    /// picture while the capture is on its way; a click opens it in Captures.
    func canvasToast(deviceID: String, page: Bool = false) -> CanvasToast? {
        guard (toast?.capture?.isFullPage == true) == page else { return nil }
        guard let toast, toast.deviceID == deviceID else { return nil }
        // A video's own picture is the framed poster: its raw first picture (`preview`) fills the circle instead.
        let picture = toast.capture?.kind == .video
            ? toast.preview ?? toast.capture.flatMap { smallThumbnail(for: $0) }
            : toast.capture.flatMap { smallThumbnail(for: $0) } ?? toast.preview
        let symbol = toast.capture?.kind == .video ? "video" : "trail.image"
        let id = toast.id
        return CanvasToast(
            id: page ? deviceID : id.uuidString,
            leading: picture.map { .image(Image(nsImage: $0)) } ?? .symbol(symbol),
            title: toast.capture?.pageLimit != nil ? "captures.page.partial" :
                (toast.capture?.kind == .video ? "captures.saved.video" : "captures.saved.image"),
            help: "captures.saved.help",
            // The preview waits for its capture (Wi-Fi can take seconds); the saved capture gets its own time.
            lifetime: toast.capture == nil ? nil : .milliseconds(2500),
            closable: toast.capture != nil,
            action: { [weak self] in self?.show(toast.capture) },
            dismiss: { [weak self] in
                guard self?.toast?.id == id else { return }
                withAnimation(.smooth(duration: 0.35)) { self?.dismissToast() }
            }
        )
    }

    func delete(_ ids: Set<String>) {
        guard let service, !ids.isEmpty else { return }
        all.removeAll { ids.contains($0.captureID) }
        if let shown = toast?.capture, ids.contains(shown.id) { toast = nil }
        publish()
        Task {
            do {
                _ = try await service.deleteCaptures(captureIDs: Array(ids))
            } catch {
                DesktopLog.runtime.error("Captures not deleted error=\(error: error)")
            }
            await refresh()
        }
    }

    // MARK: Images

    /// An image capture just started on `deviceID` with the mirror's picture of the screen: the toast shows it at
    /// once, and the same toast takes the capture when it arrives (`added`), so nothing waits on the device's PNG.
    func imageStarted(deviceID: String, preview: NSImage) {
        toast = CaptureToast(deviceID: deviceID, preview: preview)
    }

    /// Whether an image capture on `deviceID` shows its preview and waits for the capture.
    func hasPendingImage(deviceID: String) -> Bool {
        toast.map { $0.deviceID == deviceID && $0.capture == nil } ?? false
    }

    /// The image capture announced by `imageStarted` failed or was cancelled: its toast leaves.
    func imageAbandoned(deviceID: String) {
        if let toast, toast.deviceID == deviceID, toast.capture == nil { self.toast = nil }
    }

    /// Keeps an image the daemon just captured: copies it, shows its thumbnail, and swaps the copy
    /// for the framed picture once the daemon drew it.
    func added(_ capture: Capture, png: Data, pasteboard: NSPasteboard = .general) {
        replace(capture)
        guard let shown = images.first(where: { $0.id == capture.captureID }) else {
            if let deviceID = capture.deviceID { imageAbandoned(deviceID: deviceID) }
            return
        }
        if let image = NSImage(data: png) { pictures.setObject(image, forKey: "screen-\(shown.capture.path)" as NSString) }
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        copied = shown.isFullPage || pasteboard !== NSPasteboard.general ? nil : (shown.id, pasteboard.changeCount)
        // The toast the preview opened takes the capture (same identity: no second toast); else a new one.
        if var pending = toast, pending.deviceID == shown.deviceID, pending.capture == nil {
            pending.capture = shown
            toast = pending
        } else {
            toast = CaptureToast(capture: shown)
        }
        if !shown.isFullPage { watchPreview(shown.id) }
    }

    /// The preview is drawn after the capture returns: a few looks until it is there.
    private func watchPreview(_ captureID: String) {
        previewWatch?.cancel()
        previewWatch = Task { [weak self] in
            for delay in [0.4, 0.8, 1.5, 3, 6] {
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    return
                }
                guard let self else { return }
                await refresh()
                guard let capture = all.first(where: { $0.captureID == captureID }), capture.preview != nil else { continue }
                if let copied, copied.id == captureID,
                   copied.changeCount == NSPasteboard.general.changeCount,
                   let shown = images.first(where: { $0.id == captureID }),
                   let framed = framedImage(for: shown),
                   let tiff = framed.tiffRepresentation,
                   let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setData(png, forType: .png)
                    self.copied = (captureID, NSPasteboard.general.changeCount)
                }
                return
            }
        }
    }

    /// The raw screen of an image.
    func image(for capture: DesktopCapture) -> NSImage? {
        guard let file = capture.capture.image?.file else { return nil }
        return picture("screen-\(capture.capture.path)", url: capture.capture.url(file))
    }

    /// The first picture in the device's frame (3D for a foldable), as the daemon drew it.
    func framedImage(for capture: DesktopCapture) -> NSImage? {
        guard let preview = capture.capture.preview else { return nil }
        return picture("preview-\(capture.capture.path)", url: capture.capture.url(preview))
    }

    /// A small decoded thumbnail for the saved-capture toast: the raw screen of an image, or the
    /// framed poster of a video. ImageIO decodes straight to `maxPixels`, so a full screen never
    /// lands in memory for a 30-point circle.
    func smallThumbnail(for capture: DesktopCapture, maxPixels: Int = 96) -> NSImage? {
        let file = capture.capture.image?.file ?? capture.capture.preview
        guard let file else { return nil }
        let key = "small-\(maxPixels)-\(capture.capture.path)-\(file)" as NSString
        if let cached = pictures.object(forKey: key) { return cached }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let source = CGImageSourceCreateWithURL(capture.capture.url(file) as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        let image = NSImage(cgImage: cg, size: CGSize(width: cg.width, height: cg.height))
        pictures.setObject(image, forKey: key)
        return image
    }

    /// The file a drag hands other apps: the raw image, or the video's first panel.
    func url(for capture: DesktopCapture) -> URL {
        if let file = capture.capture.image?.file { return capture.capture.url(file) }
        if let segment = capture.capture.video?.segments.first { return capture.capture.url(segment.file) }
        return URL(fileURLWithPath: capture.capture.path, isDirectory: true)
    }

    /// What the grid draws: the framed picture (else the raw screen) without its transparent
    /// margin, so a device fills its cell the same whatever canvas the daemon drew it on (an image's
    /// preview is tight, a video's poster is a small device on a big square).
    func gridImage(for capture: DesktopCapture) -> NSImage? {
        if capture.isFullPage { return smallThumbnail(for: capture, maxPixels: 768) }
        // The framed picture arrives after the raw one: each has its own entry.
        let key = "grid-\(capture.capture.path)-\(capture.capture.preview ?? "raw")"
        if let cached = pictures.object(forKey: key as NSString) { return cached }
        guard let source = framedImage(for: capture) ?? image(for: capture) else { return nil }
        let trimmed = Self.trimmed(source)
        pictures.setObject(trimmed, forKey: key as NSString)
        return trimmed
    }

    /// The image cropped to its visible (non-transparent) bounds, found on a small copy.
    private static func trimmed(_ image: NSImage) -> NSImage {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil), cg.width > 0, cg.height > 0 else {
            return image
        }
        let side = 256
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return image }
        var minX = side, minY = side, maxX = -1, maxY = -1
        for y in 0 ..< side {
            for x in 0 ..< side where pixels[(y * side + x) * 4 + 3] > 12 {
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        // Nothing found, or already tight: keep it.
        guard maxX >= minX, maxY >= minY, minX > 1 || minY > 1 || maxX < side - 2 || maxY < side - 2 else { return image }
        let scaleX = Double(cg.width) / Double(side), scaleY = Double(cg.height) / Double(side)
        let rect = CGRect(
            x: Double(minX) * scaleX,
            y: Double(minY) * scaleY,
            width: Double(maxX - minX + 1) * scaleX,
            height: Double(maxY - minY + 1) * scaleY
        ).integral.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        guard let cropped = cg.cropping(to: rect) else { return image }
        return NSImage(cgImage: cropped, size: CGSize(width: cropped.width, height: cropped.height))
    }

    private func picture(_ key: String, url: URL) -> NSImage? {
        if let image = pictures.object(forKey: key as NSString) { return image }
        guard let image = NSImage(contentsOf: url) else { return nil }
        pictures.setObject(image, forKey: key as NSString)
        return image
    }

    // MARK: Video

    func isRecording(deviceID: String) -> Bool { recording[deviceID] != nil }

    /// When the video recording `deviceID` started, on the daemon's clock (the same host).
    func recordingStartedAt(deviceID: String) -> Date? {
        guard let captureID = recording[deviceID] else { return nil }
        return all.first { $0.captureID == captureID }?.createdAt
    }

    /// Starts recording the device, or stops the video recording it. Returns the mapped error if
    /// the daemon rejected the request so the active workspace can present it.
    @discardableResult
    func toggleRecording(deviceID: String) async -> PresentationError? {
        guard let service else { return nil }
        lastError = nil
        do {
            if let captureID = recording[deviceID] {
                // The last views drawn reach the video before it closes.
                viewSender?.cancel()
                await sendViews()
                let capture = try await service.stopCapture(captureID: captureID)
                replace(capture)
                // Only the toast announces it; the window opens from a click.
                if let video = videos.first(where: { $0.id == capture.captureID }) {
                    // The toast takes the video's first picture, raw (no device frame, so it fills the circle), and
                    // shows with it: never the video symbol first, then a framed poster.
                    var shown = CaptureToast(capture: video)
                    shown.preview = await VideosFormat.firstPicture(video)
                    toast = shown
                }
                watchPreview(capture.captureID)
            } else {
                guard await confirmSound(deviceID) else { return nil }
                let capture = try await service.startCapture(
                    deviceID: deviceID,
                    kind: .video,
                    applicationID: selectedApplication(deviceID)
                )
                replace(capture)
                // A still device draws nothing new: the view it shows now opens the video.
                if let pose = currentView(deviceID) { recordView(deviceID: deviceID, pose: pose) }
            }
            return nil
        } catch {
            lastError = error.localizedDescription
            DesktopLog.runtime.error("Video recording toggle failed error=\(error: error)")
            await refresh()
            return PresentationError.map(error)
        }
    }

    /// A pose the 3D mirror drew, as drawn (the hinge, the rotation, the turning share): the
    /// daemon keeps the last for the device's next image and puts them on a video recording on
    /// it. Sent in batches; a pose equal to the last one adds nothing.
    func recordView(deviceID: String, pose: FoldPose) {
        if let last = pendingViews.last(where: { $0.deviceID == deviceID }), last.pose == pose { return }
        pendingViews.append((deviceID, .now, pose))
        guard viewSender == nil else { return }
        viewSender = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.viewBatchInterval)
            } catch {
                return
            }
            await self?.sendViews()
        }
    }

    static let viewBatchInterval: Duration = .milliseconds(250)

    /// Before an image is kept: the view the mirror shows now, and every one still pending, reach
    /// the daemon.
    func prepareImage(deviceID: String) async {
        if let pose = currentView(deviceID) {
            pendingViews.append((deviceID, .now, pose))
        }
        viewSender?.cancel()
        await sendViews()
    }

    private func sendViews() async {
        viewSender = nil
        let batch = pendingViews
        pendingViews.removeAll()
        guard let service, !batch.isEmpty else { return }
        let now = ContinuousClock.now
        for deviceID in Set(batch.map(\.deviceID)) {
            let views = batch.filter { $0.deviceID == deviceID }.map { item in
                let rotation = item.pose.scene.vector
                return CaptureView(
                    ageMilliseconds: Int64(max(0, (now - item.at) / .milliseconds(1))),
                    hingeAngleDegrees: min(max(item.pose.hingeAngle, 0), 180),
                    rotation: [Double(rotation.x), Double(rotation.y), Double(rotation.z), Double(rotation.w)],
                    foldTurnShare: min(max(item.pose.foldTurnShare, 0), 1)
                )
            }
            do {
                try await service.appendCaptureViews(deviceID: deviceID, views: views)
            } catch {
                DesktopLog.runtime.debug("3D views not kept count=\(views.count, privacy: .public) error=\(error: error)")
            }
        }
    }

    // MARK: Export

    /// Exports through the daemon (the CLI and MCP export the same way) and moves the file to
    /// `url`; reveals it in Finder unless asked not to.
    func export(_ capture: DesktopCapture, options: CaptureExportOptions, to url: URL, reveal: Bool = true) async {
        guard let service, exports[capture.id] == nil else { return }
        lastError = nil
        let attempt = CaptureExportAttempt(capture: capture.capture)
        exports[capture.id] = attempt
        defer { exports.removeValue(forKey: capture.id) }
        do {
            let export = try await attempt.run(options: options) { request in
                try await service.exportCapture(capture.reference, options: request)
            } recover: {
                try await self.recoverExport(attempt, of: capture, from: service)
            }
            // `url` came from a save panel that already asked to replace; the previous file stays until the new one is whole.
            try CaptureFilePublisher.save(.file(URL(fileURLWithPath: export.path), consume: true), replacing: url)
            if reveal { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        } catch {
            lastError = error is TrailClientError
                ? String(localized: TrailErrorWording.message(for: error))
                : error.localizedDescription
            DesktopLog.runtime.error("Capture export failed error=\(error: error)")
        }
    }

    private func recoverExport(
        _ attempt: CaptureExportAttempt, of capture: DesktopCapture, from service: any DesktopCaptureServicing
    ) async throws -> CaptureExportStatus? {
        // A package opened outside the gallery is not part of the captures topic.
        guard capture.inGallery else {
            let value = try await service.readCapture(path: capture.capture.path)
            return attempt.receipt(in: value)
        }
        // Reconnection markers keep the last listing; only a listing says where the receipt is.
        let listings = await service.observeCaptures().compactMap { observed -> Capture?? in
            guard case let .value(captures) = observed else { return nil }
            return .some(captures.captures.first { $0.id == capture.id })
        }
        return try await attempt.settledReceipt(in: listings) {
            try await service.readCapture(path: capture.capture.path)
        }
    }

    /// An image exported in its device frame or raw, as PNG data, for the clipboard or a file.
    func exportedImage(_ capture: DesktopCapture, framed: Bool) async -> Data? {
        guard framed && !capture.isFullPage else {
            guard let file = capture.capture.image?.file else { return nil }
            do {
                return try Data(contentsOf: capture.capture.url(file))
            } catch {
                DesktopLog.runtime.error("Capture image unreadable error=\(error: error)")
                return nil
            }
        }
        guard let service else { return nil }
        do {
            let export = try await service.exportCapture(
                capture.reference,
                options: CaptureExportOptions(framed: true, background: "none")
            )
            let url = URL(fileURLWithPath: export.path)
            defer {
                do {
                    try FileManager.default.removeItem(at: url)
                } catch {
                    DesktopLog.runtime.debug("Exported image left in its folder error=\(error: error)")
                }
            }
            return try Data(contentsOf: url)
        } catch {
            lastError = error.localizedDescription
            DesktopLog.runtime.error("Framed image export failed error=\(error: error)")
            return nil
        }
    }
}
