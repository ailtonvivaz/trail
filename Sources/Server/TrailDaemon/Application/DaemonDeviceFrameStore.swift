import Crypto
import Foundation
import TrailRuntime

/// The cache-safe result exposed to the wire layer. Layer bytes deliberately stay in the
/// content-addressed cache and are read through `readAsset`, never embedded in this descriptor.
///
/// `sessionID`/`generation` are absent for a shell resolved from host metadata without a Session
/// (stopped, booting or not-yet-ready device): the portrait shell of the device type.
struct DaemonDeviceFrameResolution: Sendable, Hashable {
    let manifest: DaemonDeviceFrameManifest
    let sessionID: String?
    let generation: UInt64?
    let resolvedAtMonotonicNanoseconds: UInt64
}

struct DaemonDeviceFrameAsset: Sendable, Hashable {
    let deviceID: DeviceID
    let revision: String
    let sha256: String
    let contentType: String
    let data: Data
}

/// On-disk manifest. It intentionally contains only canonical, portable descriptor data; there
/// are no host paths, URLs, or provider implementation identifiers in this format.
struct DaemonDeviceFrameManifest: Codable, Sendable, Hashable {
    struct Layer: Codable, Sendable, Hashable {
        let role: DeviceFrameLayerRole
        let maskPolarity: DeviceFrameMaskPolarity?
        let pixelSize: ScreenPixelSize
        let sourceRect: ScreenRect
        let destinationRect: ScreenRect
        let contentType: String
        let sha256: String
        let byteCount: Int
    }

    struct Button: Codable, Sendable, Hashable {
        let button: HardwareButton
        let rect: ScreenRect
        /// The cap, inline: a few kilobytes, part of the frame's revision.
        let artwork: DeviceFrameButtonArtwork?
    }

    let schemaVersion: Int
    let deviceID: DeviceID
    let sourceRevision: String
    let revision: String
    let screenGeometry: ScreenGeometry
    let frameSize: ScreenPixelSize
    let displayRect: ScreenRect
    let cornerRadii: DeviceFrameCornerRadii
    let layers: [Layer]
    let buttons: [Button]
}

/// Serializes finite frame resolution per device generation and screen geometry, and owns the
/// disk cache. A new generation or a new geometry within it (a foldable lighting another panel,
/// a rotation) asks the Runtime once; later consumers of that same pair coalesce on the in-flight
/// work or reuse its manifest.
actor DaemonDeviceFrameStore {
    /// 2: hardware buttons. 3: their caps, drawn apart from the shell. 4: the well's own rect. A cached
    /// manifest of another version is resolved again.
    private static let schemaVersion = 4
    private static let manifestFilename = "manifest.json"
    private static let assetsDirectoryName = "assets"
    private static let supportedContentTypes: Set<String> = [
        "image/png",
        "image/jpeg",
        "image/webp",
        "image/svg+xml",
        "image/avif",
    ]

    private struct GenerationKey: Hashable, Sendable {
        let deviceID: DeviceID
        let generation: UInt64
        let geometry: ScreenGeometry
    }

    private struct ResolvedCore: Sendable, Hashable {
        let manifest: DaemonDeviceFrameManifest
        let sessionID: String
        let generation: UInt64
        let resolvedAtMonotonicNanoseconds: UInt64

        init(snapshot: DeviceFrameSnapshot, manifest: DaemonDeviceFrameManifest) {
            self.manifest = manifest
            self.sessionID = snapshot.sessionID
            self.generation = snapshot.generation
            self.resolvedAtMonotonicNanoseconds = snapshot.resolvedAtMonotonicNanoseconds
        }

        var response: DaemonDeviceFrameResolution {
            .init(
                manifest: manifest,
                sessionID: sessionID,
                generation: generation,
                resolvedAtMonotonicNanoseconds: resolvedAtMonotonicNanoseconds
            )
        }
    }

    private let directory: URL
    private var resolvedByGeneration: [GenerationKey: ResolvedCore] = [:]
    /// Session-less shells are static per device type, so one manifest per device suffices.
    private var shellByDevice: [DeviceID: DaemonDeviceFrameManifest] = [:]
    private var inFlight: [GenerationKey: Task<ResolvedCore, Error>] = [:]
    /// Bumped by `invalidate`; a resolution that started under an older count is not cached.
    private var invalidations: [DeviceID: Int] = [:]

    init(directory: URL) {
        self.directory = directory.standardizedFileURL
    }

    func resolve(using access: DeviceSessionAccess) async throws -> DaemonDeviceFrameResolution {
        let geometry = try await access.screenGeometry().geometry
        let key = GenerationKey(
            deviceID: access.deviceID,
            generation: access.generation,
            geometry: geometry
        )
        if let resolved = resolvedByGeneration[key] {
            return resolved.response
        }
        if let task = inFlight[key] {
            return try await task.value.response
        }

        // The task is shared only for this generation. Its caller awaits it inside
        // `RuntimeCoordinator.withSession`, so the access remains lease-owned until the finite
        // provider read has completed. Keeping the disk materialization in this task also avoids
        // blocking this actor while concurrent consumers join it.
        let cacheDirectory = directory
        let task = Task<ResolvedCore, Error> {
            guard let snapshot = try await access.resolveDeviceFrame() else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "A physical device frame is not available for this device.",
                    details: [.init(key: "deviceId", value: access.deviceID.rawValue)]
                )
            }
            guard snapshot.deviceID == access.deviceID,
                  snapshot.generation == access.generation,
                  snapshot.sessionID == access.sessionID
            else {
                throw TrailError(
                    code: .protocolMismatch,
                    message: "The Runtime returned a device frame for a different Session."
                )
            }
            let manifest = try Self.manifest(deviceID: snapshot.deviceID, frame: snapshot.frame)
            try Self.publish(manifest, frame: snapshot.frame, in: cacheDirectory)
            return ResolvedCore(snapshot: snapshot, manifest: manifest)
        }
        inFlight[key] = task
        let invalidation = invalidations[key.deviceID, default: 0]

        do {
            let resolved = try await task.value
            guard invalidation == invalidations[key.deviceID, default: 0] else {
                // The host configuration changed while this ran: answer it, keep nothing.
                return resolved.response
            }
            // Earlier generations of this device can no longer be asked for.
            resolvedByGeneration = resolvedByGeneration.filter {
                $0.key.deviceID != key.deviceID || $0.key.generation == key.generation
            }
            resolvedByGeneration[key] = resolved
            inFlight[key] = nil
            return resolved.response
        } catch {
            if invalidation == invalidations[key.deviceID, default: 0] { inFlight[key] = nil }
            throw error
        }
    }

    /// Forgets what was resolved for the device after its host configuration changed (a
    /// repaired shell), so the next request resolves it again. Published assets stay on disk:
    /// they are content-addressed and harmless.
    func invalidate(deviceID: DeviceID) {
        resolvedByGeneration = resolvedByGeneration.filter { $0.key.deviceID != deviceID }
        // A resolution already running read the configuration before the change: new requests
        // must not join it, and its result is not cached.
        inFlight = inFlight.filter { $0.key.deviceID != deviceID }
        shellByDevice[deviceID] = nil
        invalidations[deviceID, default: 0] += 1
    }

    /// Publishes a Session-less shell (`RuntimeCoordinator.resolveShellFrame`) into the same
    /// content-addressed cache, so its layers are read through `readAsset` like a live frame.
    func publishShell(
        _ frame: PlatformDeviceFrame,
        deviceID: DeviceID,
        resolvedAtMonotonicNanoseconds: UInt64
    ) throws -> DaemonDeviceFrameResolution {
        let manifest: DaemonDeviceFrameManifest
        if let cached = shellByDevice[deviceID], cached.sourceRevision == frame.sourceRevision {
            manifest = cached
        } else {
            manifest = try Self.manifest(deviceID: deviceID, frame: frame)
            try Self.publish(manifest, frame: frame, in: directory)
            shellByDevice[deviceID] = manifest
        }
        return DaemonDeviceFrameResolution(
            manifest: manifest,
            sessionID: nil,
            generation: nil,
            resolvedAtMonotonicNanoseconds: resolvedAtMonotonicNanoseconds
        )
    }

    /// Cache-only read used by the binary endpoint. It never opens a DeviceSession and cannot
    /// cause a provider, emulator, or simulator call.
    func readAsset(
        deviceID: DeviceID,
        revision: String,
        sha256: String
    ) throws -> DaemonDeviceFrameAsset {
        guard Self.isDigest(revision), Self.isDigest(sha256) else {
            throw TrailError(
                code: .invalidArgument,
                message: "The device frame asset identity is invalid."
            )
        }
        let frameDirectory = Self.frameDirectory(
            in: directory,
            deviceID: deviceID,
            revision: revision
        )
        let manifestURL = frameDirectory.appendingPathComponent(Self.manifestFilename)
        let manifest: DaemonDeviceFrameManifest
        do {
            manifest = try JSONDecoder().decode(
                DaemonDeviceFrameManifest.self,
                from: Data(contentsOf: manifestURL)
            )
        } catch {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The requested device frame asset is not present in the daemon cache.",
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "revision", value: revision),
                ]
            )
        }
        guard manifest.schemaVersion == Self.schemaVersion,
              manifest.deviceID == deviceID,
              manifest.revision == revision,
              let layer = manifest.layers.first(where: { $0.sha256 == sha256 })
        else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The requested device frame asset is not present in the daemon cache.",
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "revision", value: revision),
                ]
            )
        }

        let assetURL = frameDirectory
            .appendingPathComponent(Self.assetsDirectoryName, isDirectory: true)
            .appendingPathComponent(layer.sha256)
        let data: Data
        do {
            data = try Data(contentsOf: assetURL, options: .mappedIfSafe)
        } catch {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The requested device frame asset is not present in the daemon cache.",
                details: [.init(key: "sha256", value: sha256)]
            )
        }
        guard data.count == layer.byteCount,
              Self.digest(data) == layer.sha256
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The cached device frame asset failed its integrity check.",
                details: [.init(key: "sha256", value: sha256)]
            )
        }
        return .init(
            deviceID: deviceID,
            revision: revision,
            sha256: sha256,
            contentType: layer.contentType,
            data: data
        )
    }

    private static func manifest(
        deviceID: DeviceID,
        frame: PlatformDeviceFrame
    ) throws -> DaemonDeviceFrameManifest {
        let layers = try frame.layers.map { layer -> DaemonDeviceFrameManifest.Layer in
            guard supportedContentTypes.contains(layer.contentType),
                  layer.data.count <= DeviceFrameLimits.maximumAssetBytes,
                  digest(layer.data) == layer.sha256
            else {
                throw TrailError(
                    code: .protocolMismatch,
                    message: "The Runtime returned an invalid device frame layer."
                )
            }
            return .init(
                role: layer.role,
                maskPolarity: layer.maskPolarity,
                pixelSize: layer.pixelSize,
                sourceRect: layer.sourceRect,
                destinationRect: layer.destinationRect,
                contentType: layer.contentType,
                sha256: layer.sha256,
                byteCount: layer.data.count
            )
        }
        let buttons = frame.buttons.map { DaemonDeviceFrameManifest.Button(button: $0.button, rect: $0.rect, artwork: $0.artwork) }
        let unsigned = UnsignedManifest(
            schemaVersion: schemaVersion,
            deviceID: deviceID,
            sourceRevision: frame.sourceRevision,
            screenGeometry: frame.screenGeometry,
            frameSize: frame.frameSize,
            displayRect: frame.displayRect,
            cornerRadii: frame.cornerRadii,
            layers: layers,
            buttons: buttons
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let revision = digest(try encoder.encode(unsigned))
        return .init(
            schemaVersion: schemaVersion,
            deviceID: deviceID,
            sourceRevision: frame.sourceRevision,
            revision: revision,
            screenGeometry: frame.screenGeometry,
            frameSize: frame.frameSize,
            displayRect: frame.displayRect,
            cornerRadii: frame.cornerRadii,
            layers: layers,
            buttons: buttons
        )
    }

    private static func publish(
        _ manifest: DaemonDeviceFrameManifest,
        frame: PlatformDeviceFrame,
        in cacheDirectory: URL
    ) throws {
        let manager = FileManager.default
        let deviceDirectory = cacheDirectory.appendingPathComponent(
            safeDeviceDirectoryName(manifest.deviceID),
            isDirectory: true
        )
        let finalDirectory = deviceDirectory.appendingPathComponent(manifest.revision, isDirectory: true)
        let finalManifest = finalDirectory.appendingPathComponent(manifestFilename)
        if manager.fileExists(atPath: finalManifest.path) {
            return
        }

        try manager.createDirectory(at: deviceDirectory, withIntermediateDirectories: true)
        let temporaryDirectory = deviceDirectory.appendingPathComponent(
            ".pending-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        try manager.createDirectory(at: temporaryDirectory, withIntermediateDirectories: false)
        let assetsDirectory = temporaryDirectory.appendingPathComponent(assetsDirectoryName, isDirectory: true)
        try manager.createDirectory(at: assetsDirectory, withIntermediateDirectories: false)
        for layer in frame.layers {
            let assetURL = assetsDirectory.appendingPathComponent(layer.sha256)
            try layer.data.write(to: assetURL, options: .atomic)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(manifest).write(
            to: temporaryDirectory.appendingPathComponent(manifestFilename),
            options: .atomic
        )
        do {
            try manager.moveItem(at: temporaryDirectory, to: finalDirectory)
        } catch {
            // A second daemon should never race this process (the registry lock enforces that),
            // but tolerate an already-complete immutable publication instead of overwriting it.
            guard manager.fileExists(atPath: finalManifest.path) else { throw error }
        }
    }

    private static func frameDirectory(
        in cacheDirectory: URL,
        deviceID: DeviceID,
        revision: String
    ) -> URL {
        cacheDirectory
            .appendingPathComponent(safeDeviceDirectoryName(deviceID), isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
    }

    private static func safeDeviceDirectoryName(_ deviceID: DeviceID) -> String {
        let safeBytes = deviceID.rawValue.utf8.map { byte -> UInt8 in
            switch byte {
            case 48 ... 57, 65 ... 90, 97 ... 122, 45, 95:
                byte
            default:
                95
            }
        }
        let stem = String(decoding: safeBytes.prefix(80), as: UTF8.self)
        return "\(stem)-\(digest(Data(deviceID.rawValue.utf8)).prefix(16))"
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
        }
    }

    private struct UnsignedManifest: Codable, Sendable {
        let schemaVersion: Int
        let deviceID: DeviceID
        let sourceRevision: String
        let screenGeometry: ScreenGeometry
        let frameSize: ScreenPixelSize
        let displayRect: ScreenRect
        let cornerRadii: DeviceFrameCornerRadii
        let layers: [DaemonDeviceFrameManifest.Layer]
        let buttons: [DaemonDeviceFrameManifest.Button]
    }
}
