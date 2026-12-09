import Foundation
import Synchronization
import TrailIOSDeviceFrame
import TrailRuntime

/// One physical device's DeviceKit frame: the device type found by its hardware model and the
/// shared renderer, which keeps its single-flight lookup and rasterization cache.
///
/// The chrome's buttons stay pressable, like the Simulator's: the Desktop presses them through the
/// Session's live hardware button edges, which Indigo carries to the iPhone (side button, volume, Action).
final class IOSPhysicalDeviceFrame: Sendable {
    let resolver: IOSDeviceFrameResolver
    private let source: IOSModelDeviceTypeSource

    init(
        deviceID: DeviceID,
        hardwareModel: String,
        directories: [URL],
        chromeRoot: URL?,
        renderer: (any IOSDeviceFrameRendering)?
    ) {
        let source = IOSModelDeviceTypeSource(modelIdentifier: hardwareModel, directories: directories)
        self.source = source
        resolver = IOSDeviceFrameResolver(
            deviceUDID: deviceID.nativeIdentifier,
            deviceTypeSource: source,
            pressableButtons: true,
            chromeRoot: chromeRoot ?? deviceKitChromeRoot,
            renderer: renderer ?? CoreGraphicsIOSDeviceFrameRenderer()
        )
    }

    /// The upright shell, from the device type's own screen size; no Session needed.
    func resolveShell() async throws -> PlatformDeviceFrame? {
        guard let geometry = try await source.portraitScreenGeometry() else { return nil }
        return try await resolver.resolve(screenGeometry: geometry)
    }
}

/// The adapter's frames, one per physical device and hardware model.
final class IOSDeviceFrameResolvers: Sendable {
    private let directories: [URL]
    private let chromeRoot: URL?
    private let renderer: (any IOSDeviceFrameRendering)?
    private let frames = Mutex<[DeviceID: (model: String, frame: IOSPhysicalDeviceFrame)]>([:])

    /// The defaults read Apple's DeviceKit installation; tests inject a fixture root and a renderer.
    init(
        directories: [URL] = IOSModelDeviceTypeSource.defaultDeviceTypeDirectories,
        chromeRoot: URL? = nil,
        renderer: (any IOSDeviceFrameRendering)? = nil
    ) {
        self.directories = directories
        self.chromeRoot = chromeRoot
        self.renderer = renderer
    }

    /// Nil when the descriptor has no real hardware model (lockdown could not be read).
    func frame(for device: DeviceDescriptor) -> IOSPhysicalDeviceFrame? {
        guard let model = device.hardwareModel, !model.isEmpty, model != "unknown" else { return nil }
        let deviceID = device.deviceID
        return frames.withLock { frames in
            if let existing = frames[deviceID], existing.model == model { return existing.frame }
            let created = IOSPhysicalDeviceFrame(
                deviceID: deviceID,
                hardwareModel: model,
                directories: directories,
                chromeRoot: chromeRoot,
                renderer: renderer
            )
            frames[deviceID] = (model, created)
            return created
        }
    }
}
