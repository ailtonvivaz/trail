import Foundation

/// What a device model shows. `foldable3d` is a multi-panel device with a real
/// hinge (the iOS Simulator's iPhone Duo, an Android Emulator fold).
public enum DeviceModelKind: String, Codable, Hashable, Sendable, CaseIterable {
    case foldable3d
}

public enum DeviceModelFormat: String, Codable, Hashable, Sendable, CaseIterable {
    /// Apple's model asset (the iPhone Duo's).
    case usdz
    /// An Android fold's skin art, packed by Trail (`AndroidFoldArtPackage`); the client builds
    /// the model from it.
    case androidFoldArt

    /// File extension a downloaded model keeps.
    public var fileExtension: String { rawValue }
}

/// A content-addressed 3D model of one device, served by the daemon that found it on its host.
/// The bytes are not part of the descriptor: `TrailClient.downloadDeviceModel`
/// reads them in bounded chunks and checks size and `sha256`. `sourceRevision` names where the
/// host found the model (toolchain build, relative path, modification time) and never carries an
/// absolute host path.
public struct DeviceModelDescriptor: Codable, Hashable, Sendable {
    /// Largest model the protocol carries.
    public static let maximumByteCount = 64 * 1_024 * 1_024

    public let deviceID: String
    public let kind: DeviceModelKind
    public let format: DeviceModelFormat
    public let sha256: String
    public let byteCount: Int
    public let sourceRevision: String
    /// The finishes the model carries (for example Dark and Light).
    public let variants: [String]
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        kind: DeviceModelKind,
        format: DeviceModelFormat,
        sha256: String,
        byteCount: Int,
        sourceRevision: String,
        variants: [String],
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.kind = kind
        self.format = format
        self.sha256 = sha256
        self.byteCount = byteCount
        self.sourceRevision = sourceRevision
        self.variants = variants
        self.metadata = metadata
    }
}
