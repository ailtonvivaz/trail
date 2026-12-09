import Foundation
import Testing
import TrailRuntime
import TrailTools

@testable import TrailAndroidEmulatorTools

@Suite("Android Camera durable storage")
struct AndroidCameraStorageTests {
    @Test("Prepared source path is stable by AVD")
    func stableSourcePath() throws {
        try withCameraSandbox { directory in
            let interopRoot = directory.appendingPathComponent("interop", isDirectory: true)
            let storage = try AndroidCameraStorage(
                dataDirectory: directory,
                interopRoot: interopRoot,
            )
            let restartedStorage = try AndroidCameraStorage(
                dataDirectory: directory,
                interopRoot: interopRoot,
            )
            let deviceID = try androidCameraDeviceID("Pixel 9/API 36")

            let first = try storage.sourceURL(for: deviceID)
            let second = try restartedStorage.sourceURL(for: deviceID)

            #expect(first == second)
            #expect(first.path.hasPrefix(interopRoot.standardizedFileURL.path + "/"))
            #expect(first.deletingLastPathComponent().lastPathComponent.hasPrefix("Pixel_9_API_36-"))
            #expect(first.lastPathComponent == "source.png")
        }
    }

    @Test("Sanitized AVD names retain distinct stable source paths")
    func collidingDeviceNamesRemainDistinct() throws {
        try withCameraSandbox { directory in
            let storage = try AndroidCameraStorage(
                dataDirectory: directory,
                interopRoot: directory.appendingPathComponent("interop", isDirectory: true),
            )

            let spaced = try storage.sourceURL(for: androidCameraDeviceID("Pixel 9"))
            let underscored = try storage.sourceURL(for: androidCameraDeviceID("Pixel_9"))

            #expect(spaced != underscored)
            #expect(spaced.deletingLastPathComponent().lastPathComponent.hasPrefix("Pixel_9-"))
            #expect(underscored.deletingLastPathComponent().lastPathComponent.hasPrefix("Pixel_9-"))
        }
    }

    @Test("Distinct data directories retain distinct stable interoperability namespaces")
    func distinctDataDirectoryNamespaces() throws {
        try withCameraSandbox { directory in
            let interopRoot = directory.appendingPathComponent("interop", isDirectory: true)
            let firstStorage = try AndroidCameraStorage(
                dataDirectory: directory.appendingPathComponent("profile-a", isDirectory: true),
                interopRoot: interopRoot,
            )
            let secondStorage = try AndroidCameraStorage(
                dataDirectory: directory.appendingPathComponent("profile-b", isDirectory: true),
                interopRoot: interopRoot,
            )
            let deviceID = try androidCameraDeviceID()

            let first = try firstStorage.sourceURL(for: deviceID)
            let second = try secondStorage.sourceURL(for: deviceID)

            #expect(first != second)
            #expect(first.path.hasPrefix(interopRoot.standardizedFileURL.path + "/"))
            #expect(second.path.hasPrefix(interopRoot.standardizedFileURL.path + "/"))
        }
    }

    @Test(
        "Injected unsafe interoperability roots fail with a typed error before writing",
        arguments: ["unsafe root", "unsafe\troot"],
    )
    func rejectsUnsafeInteropRoot(component: String) throws {
        try withCameraSandbox { directory in
            let interopRoot = directory.appendingPathComponent(component, isDirectory: true)

            do {
                _ = try AndroidCameraStorage(
                    dataDirectory: directory,
                    interopRoot: interopRoot,
                )
                Issue.record("Expected the unsafe interoperability root to be rejected.")
            } catch let error as TrailError {
                #expect(error.code == .invalidArgument)
                #expect(error.details == [.init(key: "field", value: "interopRoot")])
            }
            #expect(!FileManager.default.fileExists(atPath: interopRoot.path))
        }
    }

    @Test("Dot-only AVD identity cannot escape its camera directory")
    func dotDeviceKeyIsContained() throws {
        try withCameraSandbox { directory in
            let interopRoot = directory.appendingPathComponent("interop", isDirectory: true)
            let storage = try AndroidCameraStorage(
                dataDirectory: directory,
                interopRoot: interopRoot,
            )
            let source = try storage.sourceURL(for: androidCameraDeviceID(".."))

            #expect(source.standardizedFileURL.path.hasPrefix(
                interopRoot.standardizedFileURL.path + "/",
            ))
            #expect(source.deletingLastPathComponent().lastPathComponent.hasPrefix("_device-"))
        }
    }

    @Test("Preparing an image scene composes the preview and writes a content-named scene copy")
    func preparesImageScene() throws {
        try withCameraSandbox { directory in
            let inputURL = directory.appendingPathComponent("input.png")
            try AndroidCameraPNG.solid(
                canvas: AndroidCameraCanvas(width: 12, height: 8, background: .black),
            ).write(to: inputURL)
            let storage = try sandboxedCameraStorage(directory)
            let deviceID = try androidCameraDeviceID()
            let source = try CameraSource(kind: .image, path: inputURL.path, fit: .cover)

            let scenePath = try storage.prepareImageScene(source, for: deviceID)
            let composed = try #require(try storage.readSource(for: deviceID))
            let scene = try Data(contentsOf: URL(fileURLWithPath: scenePath))

            #expect(AndroidCameraPNG.dimensions(of: composed)?.width == androidCameraTestCanvas.width)
            #expect(AndroidCameraPNG.dimensions(of: composed)?.height == androidCameraTestCanvas.height)
            #expect(scene == composed)
            #expect(URL(fileURLWithPath: scenePath).lastPathComponent.hasPrefix("scene-"))
            #expect(URL(fileURLWithPath: scenePath).lastPathComponent != "source.png")
            #expect(storage.isSceneImage(scenePath, for: deviceID))
            let unsafeCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            #expect(!scenePath.unicodeScalars.contains(where: unsafeCharacters.contains))
        }
    }

    @Test("The scene image name follows its content, so a new image is a new path")
    func sceneImageNameFollowsContent() throws {
        try withCameraSandbox { directory in
            let storage = try sandboxedCameraStorage(directory)
            let deviceID = try androidCameraDeviceID()
            let black = try AndroidCameraPNG.solid(
                canvas: AndroidCameraCanvas(width: 8, height: 8, background: .black))
            let white = try AndroidCameraPNG.solid(
                canvas: AndroidCameraCanvas(width: 8, height: 8, background: .white))

            let first = try storage.sceneImageURL(for: black, deviceID: deviceID)
            let again = try storage.sceneImageURL(for: black, deviceID: deviceID)
            let second = try storage.sceneImageURL(for: white, deviceID: deviceID)

            #expect(first == again)
            #expect(first != second)
        }
    }

    @Test("Preparing the same image twice reuses the scene path")
    func preparingTwiceKeepsPath() throws {
        try withCameraSandbox { directory in
            let inputURL = directory.appendingPathComponent("input.png")
            try AndroidCameraPNG.solid(
                canvas: AndroidCameraCanvas(width: 8, height: 8, background: .black),
            ).write(to: inputURL)
            let storage = try sandboxedCameraStorage(directory)
            let deviceID = try androidCameraDeviceID()
            let source = try CameraSource(kind: .image, path: inputURL.path)

            let first = try storage.prepareImageScene(source, for: deviceID)
            let second = try storage.prepareImageScene(source, for: deviceID)

            #expect(first == second)
        }
    }

    @Test("Removing scene images keeps the named one and the preview source")
    func removesOtherSceneImages() throws {
        try withCameraSandbox { directory in
            let storage = try sandboxedCameraStorage(directory)
            let deviceID = try androidCameraDeviceID()
            let otherDevice = try androidCameraDeviceID("Other_AVD")
            let tinyPNG = try AndroidCameraPNG.solid(
                canvas: AndroidCameraCanvas(width: 1, height: 1, background: .black))
            try storage.writeSource(tinyPNG, for: deviceID)
            let folder = try storage.sourceURL(for: deviceID).deletingLastPathComponent()
            let kept = folder.appendingPathComponent("scene-0000000000000001.png")
            let stale = folder.appendingPathComponent("scene-0000000000000002.png")
            let unrelated = folder.appendingPathComponent("notes.txt")
            try Data([1]).write(to: kept)
            try Data([2]).write(to: stale)
            try Data([3]).write(to: unrelated)
            try storage.writeSource(tinyPNG, for: otherDevice)
            let otherFolder = try storage.sourceURL(for: otherDevice).deletingLastPathComponent()
            let otherScene = otherFolder.appendingPathComponent("scene-0000000000000009.png")
            try Data([9]).write(to: otherScene)

            try storage.removeSceneFiles(except: kept.path, for: deviceID)

            #expect(FileManager.default.fileExists(atPath: kept.path))
            #expect(!FileManager.default.fileExists(atPath: stale.path))
            #expect(FileManager.default.fileExists(atPath: unrelated.path))
            #expect(try FileManager.default.fileExists(atPath: storage.sourceURL(for: deviceID).path))
            #expect(FileManager.default.fileExists(atPath: otherScene.path))

            try storage.removeSceneFiles(except: nil, for: deviceID)
            #expect(!FileManager.default.fileExists(atPath: kept.path))
        }
    }

    @Test("Removing scene images before any exists is a no-op")
    func removeWithoutDirectoryIsNoOp() throws {
        try withCameraSandbox { directory in
            let storage = try sandboxedCameraStorage(directory)

            try storage.removeSceneFiles(except: nil, for: androidCameraDeviceID())
        }
    }

    @Test("Only files in the AVD's own folder named scene-* are scene images")
    func recognizesSceneImages() throws {
        try withCameraSandbox { directory in
            let storage = try sandboxedCameraStorage(directory)
            let deviceID = try androidCameraDeviceID()
            let folder = try storage.sourceURL(for: deviceID).deletingLastPathComponent()

            #expect(storage.isSceneImage(folder.appendingPathComponent("scene-1.png").path, for: deviceID))
            #expect(!storage.isSceneImage(folder.appendingPathComponent("source.png").path, for: deviceID))
            #expect(!storage.isSceneImage("/elsewhere/scene-1.png", for: deviceID))
        }
    }

    @Test("Preparing an image scene without a path is a typed invalid argument")
    func imageSceneNeedsPath() throws {
        try withCameraSandbox { directory in
            let storage = try sandboxedCameraStorage(directory)
            let source = try CameraSource(kind: .webcam, mirror: false)

            do {
                _ = try storage.prepareImageScene(source, for: androidCameraDeviceID())
                Issue.record("An image scene needs a path")
            } catch let error as TrailError {
                #expect(error.code == .invalidArgument)
                #expect(error.details == [.init(key: "field", value: "path")])
            }
        }
    }
}

