import Foundation
import TrailInstallation
import TrailRuntime
import TrailTools

struct AndroidCameraStorage: Sendable {
    let dataDirectory: URL
    let canvas: AndroidCameraCanvas
    private let interopRoot: URL

    init(
        dataDirectory: URL,
        canvas: AndroidCameraCanvas = .emulatorDefault,
    ) {
        let standardizedDataDirectory = dataDirectory.standardizedFileURL
        let resolvedInteropRoot = Self.defaultInteropRoot()
        self.dataDirectory = standardizedDataDirectory
        self.canvas = canvas
        interopRoot = resolvedInteropRoot
    }

    init(
        dataDirectory: URL,
        canvas: AndroidCameraCanvas = .emulatorDefault,
        interopRoot: URL,
    ) throws {
        let standardizedDataDirectory = dataDirectory.standardizedFileURL
        let resolvedInteropRoot = interopRoot.standardizedFileURL
        if let error = Self.validateInteropRoot(resolvedInteropRoot) { throw error }
        self.dataDirectory = standardizedDataDirectory
        self.canvas = canvas
        self.interopRoot = resolvedInteropRoot
    }

    func sourceURL(for deviceID: DeviceID) throws -> URL {
        if let error = Self.validateInteropRoot(interopRoot) { throw error }
        return interopRoot
            .appendingPathComponent(Self.stableDirectoryKey(dataDirectory.path), isDirectory: true)
            .appendingPathComponent(safeDeviceKey(deviceID.nativeIdentifier), isDirectory: true)
            .appendingPathComponent("source.png", isDirectory: false)
    }

    /// The image the Emulator scene reads. Named by content: the Emulator skips a reload whose
    /// `scene.mode` equals the current one, so a new image must be a new path.
    func sceneImageURL(for png: Data, deviceID: DeviceID) throws -> URL {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in png {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        let unpadded = String(hash, radix: 16, uppercase: false)
        let key = String(repeating: "0", count: 16 - unpadded.count) + unpadded
        return try sourceURL(for: deviceID)
            .deletingLastPathComponent()
            .appendingPathComponent("scene-\(key).png", isDirectory: false)
    }

    /// Composes `source` for the camera canvas, keeps it as the preview (`source.png`) and writes
    /// the scene copy. Returns the scene image path.
    func prepareImageScene(_ source: CameraSource, for deviceID: DeviceID) throws -> String {
        guard let path = source.path else { throw invalidSourceField("path") }
        let input = try AndroidCameraPNG.readSource(at: URL(fileURLWithPath: path))
        let composed = try AndroidCameraPNG.compose(input, canvas: canvas, fit: source.fit)
        try writeSource(composed, for: deviceID)
        let scene = try sceneImageURL(for: composed, deviceID: deviceID)
        if !FileManager.default.fileExists(atPath: scene.path) {
            try composed.write(to: scene, options: .atomic)
        }
        return scene.path
    }

    /// The prepared video the Emulator scene reads for `source` with its fit, composed once and
    /// reused: named by the source file (path, size, modification date), the fit and the canvas,
    /// so a changed fit or an edited file is a new path (the Emulator skips a reload of the same
    /// `scene.mode`) and coming back to an earlier choice finds it ready.
    func prepareVideoScene(
        _ source: CameraSource,
        for deviceID: DeviceID,
        preparer: any AndroidCameraVideoPreparing,
    ) async throws -> String {
        guard let path = source.path else { throw invalidSourceField("path") }
        let input = URL(fileURLWithPath: path)
        let values = try input.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let identity = [
            "v1",
            input.standardizedFileURL.path,
            String(values.fileSize ?? 0),
            String(values.contentModificationDate?.timeIntervalSince1970 ?? 0),
            source.fit.rawValue,
            "\(canvas.width)x\(canvas.height)",
            String(canvas.background.component),
        ].joined(separator: "|")
        let directory = try sourceURL(for: deviceID).deletingLastPathComponent()
        let scene = directory.appendingPathComponent(
            "\(Self.sceneVideoPrefix)\(Self.stableDirectoryKey(identity)).mp4",
            isDirectory: false,
        )
        if FileManager.default.fileExists(atPath: scene.path) {
            // Most recently used first when old prepared videos are trimmed.
            try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: scene.path)
            return scene.path
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Composed beside the final name and moved in whole, so a failed or cancelled export never
        // leaves a broken file that a later choice would reuse.
        let partial = directory.appendingPathComponent(".partial-\(UUID().uuidString).mp4", isDirectory: false)
        do {
            try await preparer.compose(source: input, to: partial, canvas: canvas, fit: source.fit)
            try FileManager.default.moveItem(at: partial, to: scene)
        } catch {
            if FileManager.default.fileExists(atPath: partial.path) {
                do {
                    try FileManager.default.removeItem(at: partial)
                } catch let cleanup {
                    throw TrailError(
                        code: .hostTransportUnavailable,
                        message: "The Android Camera video could not be prepared, and its partial file stays.",
                        retryable: true,
                        details: [
                            .init(key: "path", value: partial.path),
                            .init(key: "cause", value: String(describing: error)),
                            .init(key: "cleanup", value: String(describing: cleanup)),
                        ],
                    )
                }
            }
            throw error
        }
        return scene.path
    }

    /// Removes the scene files the Emulator no longer shows: every scene image other than
    /// `keeping`, and prepared videos beyond the `recentVideos` most recently used ones besides
    /// `keeping` (switching the fit back and forth reuses them). Throws the first failure after
    /// trying every file; callers treat cleanup as best effort.
    func removeSceneFiles(
        except keeping: String?,
        for deviceID: DeviceID,
        recentVideos: Int = Self.recentVideosKept,
    ) throws {
        let directory = try sourceURL(for: deviceID).deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let kept = keeping.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        var removable: [URL] = []
        var videos: [(url: URL, used: Date)] = []
        for file in files {
            let url = directory.appendingPathComponent(file)
            guard url.standardizedFileURL.path != kept else { continue }
            if file.hasPrefix(Self.sceneVideoPrefix), file.hasSuffix(".mp4") {
                let used = try url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate ?? .distantPast
                videos.append((url, used))
            } else if file.hasPrefix("scene-"), file.hasSuffix(".png") {
                removable.append(url)
            }
        }
        removable += videos.sorted { $0.used > $1.used }.dropFirst(max(0, recentVideos)).map(\.url)
        var firstError: (any Error)?
        for url in removable {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
    }

    static let sceneVideoPrefix = "scene-video-"
    static let recentVideosKept = 2

    func isSceneImage(_ path: String, for deviceID: DeviceID) -> Bool {
        guard let directory = try? sourceURL(for: deviceID).deletingLastPathComponent() else { return false }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        return url.deletingLastPathComponent().path == directory.standardizedFileURL.path
            && url.lastPathComponent.hasPrefix("scene-")
    }

    func writeSource(_ data: Data, for deviceID: DeviceID) throws {
        let target = try sourceURL(for: deviceID)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        try data.write(to: target, options: .atomic)
    }

    func readSource(for deviceID: DeviceID) throws -> Data? {
        let target = try sourceURL(for: deviceID)
        guard FileManager.default.fileExists(atPath: target.path) else { return nil }
        return try AndroidCameraPNG.readSource(at: target)
    }

    private static func defaultInteropRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(TrailProduct.dataFolderName, isDirectory: true)
            .appendingPathComponent("android-camera", isDirectory: true)
            .standardizedFileURL
    }

    private static func validateInteropRoot(_ root: URL) -> TrailError? {
        let unsafeCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard root.path.unicodeScalars.contains(where: unsafeCharacters.contains) else {
            return nil
        }
        return TrailError(
            code: .invalidArgument,
            message: "The Android Camera interoperability root contains an unsafe character.",
            details: [.init(key: "field", value: "interopRoot")],
        )
    }

    private static func stableDirectoryKey(_ value: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        let unpadded = String(hash, radix: 16, uppercase: false)
        return String(repeating: "0", count: 16 - unpadded.count) + unpadded
    }

    private func safeDeviceKey(_ identifier: String) -> String {
        let sanitized = String(
            identifier.unicodeScalars.map { scalar in
                switch scalar.value {
                case 48 ... 57, 65 ... 90, 95, 97 ... 122, 45, 46:
                    Character(String(scalar))
                default:
                    "_"
                }
            })
        let readable = sanitized == "." || sanitized == ".." ? "_device" : sanitized
        return "\(readable)-\(Self.stableDirectoryKey(identifier))"
    }

    private func invalidSourceField(_ field: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "The Android Camera source is incomplete.",
            details: [.init(key: "field", value: field)],
        )
    }
}
