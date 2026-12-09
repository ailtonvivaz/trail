import Foundation
import RealityKit
import simd

/// A foldable device's 3D model as the fold mirror draws it. The renderer, the click mapping and
/// the presentation (`FoldPresentation`, grip, pan, snap) only see this, so any device with the
/// same topology (book fold, vertical hinge, the cover on the back of the half that folds) is
/// shown the same way.
///
/// Model space is the iPhone Duo clip's, which every model keeps: centimetres, the inner face
/// toward +y, the hinge along z through the origin, the panel's top toward −z; the right half
/// (+x) stays still and the left half, which carries the cover on its back, folds over it.
@MainActor
public protocol FoldModel: AnyObject {
    /// Which device this is; decides how each panel's native buffer is mounted.
    var device: FoldDeviceModel { get }
    /// What the renderer puts in its scene.
    var root: Entity { get }
    /// The entity whose space `screens` and `body` are in.
    var meshSpace: Entity { get }
    /// Each screen surface, with texture coordinates (v up), for the click mapping.
    var screens: [FoldPanel: FoldSkinnedMesh] { get }
    /// Every triangle of the device, for occlusion of a click.
    var body: FoldSkinnedMesh { get }

    /// Poses the entities to `hingeAngle` (180 = flat open, 0 = closed) and returns the skinning
    /// matrices that pose `screens` and `body` the same way on the CPU.
    func pose(hingeAngle: Double) -> [simd_float4x4]

    /// Puts `material` on `panel`'s screen (the renderer's live texture, or black).
    func setScreenMaterial(_ material: any RealityKit.Material, for panel: FoldPanel)

    /// The finish the body is in now.
    var shell: FoldShellColor { get }

    /// Puts the body in the `shell` finish (the screens keep theirs); the model recolors its own
    /// entities, however it builds them, and a finish it is already in is a no-op.
    func applyFinish(_ shell: FoldShellColor) async throws

    /// A screen surface the model poses itself on the CPU rather than by the skin (the Pixel's
    /// crease band), in `meshSpace` as of the last `pose`. Clicks hit it as they hit `screens`.
    func posedScreen(_ panel: FoldPanel) -> FoldSkinnedMesh?

    /// The physical buttons the model can move (none for a model without press clips).
    var buttons: [FoldButtonRig] { get }

    /// How far each button is pushed in, for the next `pose`, in model units along its press:
    /// 0 at rest, positive into the body, negative out of it. A button left out is at rest.
    func setButtonPush(_ push: [FoldButton: Float])
}

extension FoldModel {
    public func posedScreen(_ panel: FoldPanel) -> FoldSkinnedMesh? { nil }
    public var buttons: [FoldButtonRig] { [] }
    public func setButtonPush(_ push: [FoldButton: Float]) {}
}

/// The devices the fold mirror has a model for. The app picks one by the device it shows; each
/// is built only from that device's own data (Apple's model read in place, Google's skin art).
public enum FoldDeviceModel: String, Codable, CaseIterable, Hashable, Sendable {
    /// Apple's iPhone Duo, `V68.usdz` read in place from the active Xcode.
    case iPhoneDuo
    /// Google's Pixel 9 Pro Fold, built from the AOSP skin art of the AVD (`pixel_9_pro_fold`).
    case pixel9ProFold
    /// Google's Pixel Fold (2023), built from the AOSP skin art of the AVD (`pixel_fold`).
    case pixelFold
    /// Google's Pixel 10 Pro Fold, built from the AOSP skin art of the AVD (`pixel_10_pro_fold`).
    case pixel10ProFold

    /// The model of a device by its hardware model (`DeviceDescriptor.hardwareModel`: the iOS
    /// Simulator device type, the Android AVD's `hw.device.name`); nil for a device without its
    /// own model, which the mirror and its captures then show in 2D. Never an approximate model.
    public init?(hardwareModel: String?) {
        switch hardwareModel {
        case "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo": self = .iPhoneDuo
        case "pixel_9_pro_fold": self = .pixel9ProFold
        case "pixel_fold": self = .pixelFold
        case "pixel_10_pro_fold": self = .pixel10ProFold
        default: return nil
        }
    }

    /// Whether every picture the device streams or records is laid out upright, as its interface
    /// draws it (Android: Trail turns the Emulator's frames upright, and the recorder sees the
    /// logical display), so only the reported content rotation turns it. The iPhone Duo hands its panels' buffers as they come, each in
    /// its own shape: native, or the inner panel laid out upright (landscape).
    public var picturesAreUpright: Bool {
        switch self {
        case .iPhoneDuo: false
        case .pixel9ProFold, .pixelFold, .pixel10ProFold: true
        }
    }

    /// Clockwise quarter turns from a panel's native buffer to its rest-pose layout (cover:
    /// closed; inner: flat, hinge vertical). The Duo's inner buffer is tall with the hinge
    /// across it; the Pixels' inner buffers already have the hinge vertical (x = 1038 of 2076 on the
    /// 9 Pro and 10 Pro Fold, 1104 of 2208 on the Pixel Fold).
    public func mounting(_ panel: FoldPanel) -> Int {
        switch self {
        case .iPhoneDuo: panel == .inner ? 1 : 0
        case .pixel9ProFold, .pixelFold, .pixel10ProFold: 0
        }
    }

    /// The panel the device lights when it boots, which a stopped device rests on; nil when the
    /// device says it itself. The iPhone Duo simulator boots closed, on its cover; an Android fold
    /// boots in its AVD's hinge default (`hw.sensor.hinge.defaults`), read from its stopped shell.
    public var bootPanel: FoldPanel? {
        switch self {
        case .iPhoneDuo: .cover
        case .pixel9ProFold, .pixelFold, .pixel10ProFold: nil
        }
    }

    /// The rigid Android model's measurements; nil for the iPhone Duo (Apple's own model).
    public var androidSpec: AndroidFoldModelSpec? {
        switch self {
        case .iPhoneDuo: nil
        case .pixel9ProFold: .pixel9ProFold
        case .pixelFold: .pixelFold
        case .pixel10ProFold: .pixel10ProFold
        }
    }

    /// The file the daemon serves for this model (`resolveDeviceModel`), the same way for every
    /// fold: Apple's `V68.usdz` for the iPhone Duo, the skin art packed for an Android fold
    /// (`AndroidFoldArtPackage`). A client reads neither Xcode nor the Android SDK: it draws.
    public var servedFormat: FoldServedModelFormat {
        switch self {
        case .iPhoneDuo: .usdz
        case .pixel9ProFold, .pixelFold, .pixel10ProFold: .androidFoldArt
        }
    }

    /// Whether the model can be loaded here, without loading it.
    public func isAvailable() async -> Bool {
        switch self {
        case .iPhoneDuo: await FoldModelLocator.modelURL() != nil
        case .pixel9ProFold, .pixelFold, .pixel10ProFold: androidSpec?.locateSkin() != nil
        }
    }

    /// Loads the model in the `shell` finish from `served`, the file the daemon served for it (a
    /// client that reads no Xcode: Trail Desktop, Trail Remote); without one, or for a model the
    /// daemon does not serve, from its own source on this Mac.
    public func load(shell: FoldShellColor, served: URL?) async throws -> (any FoldModel)? {
        if let served { return try await loadServed(from: served, shell: shell) }
        return try await load(shell: shell)
    }

    /// Loads the model in the `shell` finish from `served`, the file the daemon served for it
    /// (`servedFormat`). The one path every client takes, Trail Desktop and Trail Remote alike.
    public func loadServed(from served: URL, shell: FoldShellColor) async throws -> any FoldModel {
        switch servedFormat {
        case .usdz:
            return try await FoldModelAsset.load(from: served, shell: shell)
        case .androidFoldArt:
            guard let spec = androidSpec else { throw AndroidFoldModelError.artUnreadable(served.lastPathComponent) }
            let skin = FileManager.default.temporaryDirectory
                .appendingPathComponent("TrailFoldArt-\(UUID().uuidString)", isDirectory: true)
            defer {
                do {
                    try FileManager.default.removeItem(at: skin)
                } catch {
                    MediaLog.render.debug("Android fold art folder not removed \(error: error)")
                }
            }
            try AndroidFoldArtPackage.unpack(served, spec: spec, into: skin)
            return try await AndroidFoldModel(spec: spec, skinDirectory: skin, shell: shell)
        }
    }

    /// Loads the model in the `shell` finish; nil when its source is not on this Mac (the
    /// mirror then stays 2D).
    public func load(shell: FoldShellColor) async throws -> (any FoldModel)? {
        switch self {
        case .iPhoneDuo:
            guard let url = await FoldModelLocator.modelURL() else { return nil }
            return try await FoldModelAsset.load(from: url, shell: shell)
        case .pixel9ProFold, .pixelFold, .pixel10ProFold:
            guard let spec = androidSpec, let skin = spec.locateSkin() else { return nil }
            return try await AndroidFoldModel(spec: spec, skinDirectory: skin, shell: shell)
        }
    }
}

/// The file format the daemon serves a fold's model in (the contract's `DeviceModelFormat`).
public enum FoldServedModelFormat: String, Sendable, Hashable {
    /// Apple's model asset (the iPhone Duo's `V68.usdz`).
    case usdz
    /// An Android fold's skin art, packed (`AndroidFoldArtPackage`).
    case androidFoldArt
}
