import Foundation
import Testing
import TrailAndroidEmulator
import TrailAndroidEmulatorControl
import TrailRuntime
import TrailTools

@testable import TrailAndroidEmulatorTools

@Suite("Android Camera registry")
struct AndroidCameraRegistryTests {
    // MARK: - Describe

    @Test("A live Emulator describes immediate switching and measured geometry")
    func describesLive() async throws {
        try await withCameraFixture { fixture in
            let description = try await fixture.registry.describe(context: fixture.session.context)

            #expect(description.supportedSources == [.image, .video, .webcam])
            #expect(description.requiresColdBoot.isEmpty)
            // The Emulator crops a webcam itself: only image and video take the fit.
            #expect(description.fitSources == [.image, .video])
            // Nothing on the Emulator mirrors.
            #expect(description.mirrorSources.isEmpty)
            #expect(description.coldBootHint == nil)
            #expect(description.coldBootPolicy == .unsupported)
            #expect(description.appliesOn == .immediate)
            #expect(description.previewOrigin == .injectedSource)
            #expect(description.frame?.source == .platformDictated)
            #expect(description.frame?.safeArea == CameraFrameRect(x: 0, y: 0, width: 36, height: 48))
            #expect(description.runtime.state == .off)
            #expect(description.warnings.isEmpty)
        }
    }

    @Test("A staged target describes the cold boot every source needs and the boot flag")
    func describesStaged() async throws {
        try await withCameraFixture(target: .staged(cameraBack: nil, scene: nil)) { fixture in
            let description = try await fixture.registry.describe(context: fixture.session.context)

            #expect(description.requiresColdBoot == CameraSourceKind.allCases)
            #expect(description.coldBootHint == "-camera-back virtualscene")
            #expect(description.coldBootPolicy == .userApprovalRequired)
            #expect(description.appliesOn == .nextCameraOpen)
            #expect(description.runtime.state == .off)
            #expect(description.warnings.isEmpty)
        }
    }

    // MARK: - Live set

    @Test("Live image applies immediately: composed scene image, setEnvironment, read back")
    func liveImage() async throws {
        try await withCameraFixture { fixture in
            let (source, _) = try fixture.imageSource(named: "input.png", background: .black)
            let selection = try CameraSourceSelection(source: source, applicationID: "com.example.camera")

            let mutation = try await fixture.registry.setSource(selection, context: fixture.session.context)

            #expect(mutation.report.disposition == .committed)
            #expect(mutation.report.previous.state == .off)
            #expect(mutation.report.current.state == .active)
            #expect(mutation.report.current.activeSource == source)
            #expect(mutation.report.current.pendingSource == nil)
            #expect(mutation.report.current.applicationID == "com.example.camera")
            #expect(mutation.report.current.diagnostic == nil)
            let modes = await fixture.control.recordedSceneModes()
            #expect(modes.count == 1)
            let path = try #require(modes.first.flatMap { $0.hasPrefix("imagefile:") ? String($0.dropFirst(10)) : nil })
            #expect(URL(fileURLWithPath: path).lastPathComponent.hasPrefix("scene-"))
            #expect(fixture.storage.isSceneImage(path, for: fixture.session.context.deviceID))
            let scene = try Data(contentsOf: URL(fileURLWithPath: path))
            #expect(AndroidCameraPNG.dimensions(of: scene)?.width == androidCameraTestCanvas.width)
            #expect(AndroidCameraPNG.dimensions(of: scene)?.height == androidCameraTestCanvas.height)
            // The environment Trail sets is the whole file the Emulator replaces.
            #expect(await fixture.control.recordedSetEnvironments().first?["version"] == "1")
            #expect(await fixture.control.shownScene() == .image(path: path))
        }
    }

    @Test("A different image gets a new content-named scene path and the old image is removed")
    func imageSwitchUsesNewPathAndRemovesOld() async throws {
        try await withCameraFixture { fixture in
            let context = fixture.session.context
            let (black, _) = try fixture.imageSource(named: "black.png", background: .black)
            let (white, _) = try fixture.imageSource(named: "white.png", background: .white)

            _ = try await fixture.registry.setSource(CameraSourceSelection(source: black, applicationID: "com.example.camera"), context: context)
            _ = try await fixture.registry.setSource(CameraSourceSelection(source: white, applicationID: "com.example.camera"), context: context)

            let modes = await fixture.control.recordedSceneModes()
            #expect(modes.count == 2)
            #expect(modes[0] != modes[1])
            let first = String(modes[0].dropFirst("imagefile:".count))
            let second = String(modes[1].dropFirst("imagefile:".count))
            #expect(first != second)
            #expect(!FileManager.default.fileExists(atPath: first))
            #expect(FileManager.default.fileExists(atPath: second))
            #expect(await fixture.control.shownScene() == .image(path: second))
        }
    }

    @Test("Live video applies immediately with videofile scene.mode")
    func liveVideo() async throws {
        try await withCameraFixture { fixture in
            let video = try fixture.videoSource()
            let selection = try CameraSourceSelection(source: video, applicationID: "com.example.scanner")

            let mutation = try await fixture.registry.setSource(selection, context: fixture.session.context)

            #expect(mutation.report.current.state == .active)
            #expect(mutation.report.current.activeSource == video)
            #expect(mutation.report.current.applicationID == "com.example.scanner")
            // The Emulator reads a video composed for its canvas, never the original file.
            let prepared = try #require(await fixture.preparedVideoPath())
            #expect(prepared != video.path)
            #expect(URL(fileURLWithPath: prepared).lastPathComponent.hasPrefix("scene-video-"))
            #expect(FileManager.default.fileExists(atPath: prepared))
            #expect(await fixture.videoPreparer.composedFits() == [.contain])
        }
    }

    @Test("A video's fit is composed into a new scene file and an earlier choice is reused")
    func videoFitComposesAndCaches() async throws {
        try await withCameraFixture { fixture in
            func apply(_ fit: CameraSourceFit) async throws -> String? {
                _ = try await fixture.registry.setSource(
                    CameraSourceSelection(source: fixture.videoSource(fit: fit), applicationID: "com.example.camera"),
                    context: fixture.session.context)
                return await fixture.preparedVideoPath()
            }

            let contain = try #require(try await apply(.contain))
            let cover = try #require(try await apply(.cover))
            #expect(contain != cover)
            let containAgain = try #require(try await apply(.contain))

            #expect(containAgain == contain)
            #expect(await fixture.videoPreparer.composedFits() == [.contain, .cover])
            #expect(FileManager.default.fileExists(atPath: cover))
            let runtime = try await fixture.registry.describe(context: fixture.session.context).runtime
            #expect(runtime.activeSource?.fit == .contain)
            #expect(runtime.activeSource?.path == fixture.directory.appendingPathComponent("clip.mp4").path)
        }
    }

    @Test("A webcam reads cover: the Emulator crops the Mac camera to fill its frame")
    func webcamFitIsCover() async throws {
        try await withCameraFixture { fixture in
            let requested = try CameraSource(kind: .webcam, webcamID: androidCameraDeskID, fit: .contain, mirror: false)

            let mutation = try await fixture.registry.setSource(
                CameraSourceSelection(source: requested, applicationID: "com.example.camera"),
                context: fixture.session.context)

            #expect(mutation.report.current.activeSource?.fit == .cover)
            #expect(await fixture.control.recordedSceneModes() == ["webcam:\(androidCameraDeskID)"])
            #expect(try await fixture.registry.describe(context: fixture.session.context).runtime.activeSource?.fit == .cover)
        }
    }

    @Test("A video file that is gone is rejected before any Emulator call")
    func missingVideoRejected() async throws {
        try await withCameraFixture { fixture in
            let video = try CameraSource(kind: .video, path: fixture.directory.appendingPathComponent("gone.mp4").path)

            do {
                _ = try await fixture.registry.setSource(
                    CameraSourceSelection(source: video, applicationID: "com.example.camera"), context: fixture.session.context)
                Issue.record("A missing video file must be rejected")
            } catch let error as TrailError {
                #expect(error.code == .invalidArgument)
                #expect(error.details.first { $0.key == "reason" }?.value == "source_file_unavailable")
            }
            #expect(await fixture.control.recordedSetEnvironments().isEmpty)
        }
    }

    @Test("Live webcam by stable ID applies immediately with webcam scene.mode")
    func liveWebcamByUUID() async throws {
        try await withCameraFixture { fixture in
            let source = try CameraSource(kind: .webcam, webcamID: androidCameraDeskID, fit: .cover, mirror: false)
            let selection = try CameraSourceSelection(source: source, applicationID: "com.example.camera")

            let mutation = try await fixture.registry.setSource(selection, context: fixture.session.context)

            #expect(mutation.report.current.state == .active)
            #expect(mutation.report.current.activeSource == source)
            #expect(mutation.report.current.diagnostic == nil)
            #expect(await fixture.control.recordedSceneModes() == ["webcam:\(androidCameraDeskID)"])
        }
    }

    @Test("A webcam without an ID takes the first Mac camera")
    func liveWebcamDefaultsToFirst() async throws {
        try await withCameraFixture { fixture in
            let source = try CameraSource(kind: .webcam, mirror: false)

            let mutation = try await fixture.registry.setSource(
                CameraSourceSelection(source: source, applicationID: "com.example.camera"), context: fixture.session.context)

            #expect(mutation.report.current.state == .active)
            #expect(await fixture.control.recordedSceneModes() == ["webcam:\(androidCameraBuiltInID)"])
            // What runs names the camera the scene opened.
            #expect(mutation.report.current.activeSource?.webcamID == androidCameraBuiltInID)
        }
    }

    @Test("A webcamN label takes the Nth Mac camera", arguments: [(0, androidCameraBuiltInID), (1, androidCameraDeskID)])
    func liveWebcamByLabel(index: Int, expectedID: String) async throws {
        try await withCameraFixture { fixture in
            let source = try CameraSource(kind: .webcam, webcamID: "webcam\(index)", mirror: false)

            let mutation = try await fixture.registry.setSource(
                CameraSourceSelection(source: source, applicationID: "com.example.camera"), context: fixture.session.context)

            #expect(await fixture.control.recordedSceneModes() == ["webcam:\(expectedID)"])
            #expect(mutation.report.current.activeSource?.webcamID == expectedID)
        }
    }

    @Test("An unknown webcam is rejected as webcam_unavailable without touching the Emulator")
    func unknownWebcamRejected() async throws {
        try await withCameraFixture { fixture in
            for requested in ["webcam-missing", "webcam7"] {
                let source = try CameraSource(kind: .webcam, webcamID: requested, fit: .cover, mirror: false)
                do {
                    _ = try await fixture.registry.setSource(
                        CameraSourceSelection(source: source, applicationID: "com.example.camera"), context: fixture.session.context)
                    Issue.record("Unknown host camera \(requested) must be rejected")
                } catch let error as TrailError {
                    #expect(error.code == .invalidArgument)
                    #expect(error.details.first { $0.key == "reason" }?.value == "webcam_unavailable")
                    #expect(error.details.first { $0.key == "webcamId" }?.value == requested)
                }
            }
            #expect(await fixture.control.recordedSetEnvironments().isEmpty)
            #expect(try fixture.selectionStore.load(for: fixture.session.context.deviceID) == nil)
        }
    }

    @Test("A webcam with no Mac camera connected is webcam_unavailable")
    func noWebcamsConnected() async throws {
        try await withCameraFixture(hostCameras: []) { fixture in
            do {
                _ = try await fixture.registry.setSource(
                    CameraSourceSelection(source: CameraSource(kind: .webcam, mirror: false), applicationID: "com.example.camera"),
                    context: fixture.session.context)
                Issue.record("No camera is connected")
            } catch let error as TrailError {
                #expect(error.details.first { $0.key == "reason" }?.value == "webcam_unavailable")
                #expect(error.details.first { $0.key == "webcamId" }?.value == "default")
            }
            #expect(await fixture.control.recordedSetEnvironments().isEmpty)
        }
    }

    // MARK: - Clear

    @Test("Live clear sets the black scene and reads off")
    func liveClear() async throws {
        try await withCameraFixture { fixture in
            let context = fixture.session.context
            let source = try CameraSource(kind: .webcam, webcamID: androidCameraBuiltInID, fit: .cover, mirror: false)
            _ = try await fixture.registry.setSource(CameraSourceSelection(source: source, applicationID: "com.example.camera"), context: context)

            let mutation = try await fixture.registry.clear(context: context)

            #expect(mutation.report.disposition == .committed)
            #expect(mutation.report.previous.state == .active)
            #expect(mutation.report.previous.activeSource == source)
            #expect(mutation.report.current.state == .off)
            #expect(mutation.report.current.activeSource == nil)
            #expect(mutation.report.current.pendingSource == nil)
            #expect(mutation.report.current.applicationID == nil)
            #expect(mutation.report.current.diagnostic == nil)
            #expect(await fixture.control.recordedSceneModes().last == "color:#000000")
            #expect(try fixture.selectionStore.load(for: context.deviceID) == nil)
        }
    }

    @Test("Live clear of an image drops its scene image")
    func liveClearRemovesSceneImage() async throws {
        try await withCameraFixture { fixture in
            let context = fixture.session.context
            let (source, _) = try fixture.imageSource(named: "input.png", background: .black)
            _ = try await fixture.registry.setSource(CameraSourceSelection(source: source, applicationID: "com.example.camera"), context: context)
            let path = String(try #require(await fixture.control.recordedSceneModes().first).dropFirst("imagefile:".count))

            _ = try await fixture.registry.clear(context: context)

            #expect(!FileManager.default.fileExists(atPath: path))
        }
    }

    @Test("Clearing an already-off camera is unchanged")
    func clearWhenOffIsUnchanged() async throws {
        try await withCameraFixture { fixture in
            let mutation = try await fixture.registry.clear(context: fixture.session.context)

            #expect(mutation.report.disposition == .unchanged)
            #expect(mutation.report.current.state == .off)
        }
    }

    // MARK: - Device truth

    @Test("Describe reports a scene set outside Trail as what it is")
    func describeReportsDeviceTruth() async throws {
        try await withCameraFixture { fixture in
            await fixture.control.showSceneOutsideTrail(.webcam(id: androidCameraDeskID))

            let description = try await fixture.registry.describe(context: fixture.session.context)

            #expect(description.runtime.state == .active)
            #expect(description.runtime.activeSource?.kind == .webcam)
            #expect(description.runtime.activeSource?.webcamID == androidCameraDeskID)
            #expect(description.runtime.applicationID == nil)
        }
    }

    @Test("Video and image scenes set outside Trail show their file")
    func describeReportsOtherKinds() async throws {
        try await withCameraFixture { fixture in
            await fixture.control.showSceneOutsideTrail(.video(path: "/media/qr.mp4"))
            var runtime = try await fixture.registry.describe(context: fixture.session.context).runtime
            #expect(runtime.activeSource == (try CameraSource(kind: .video, path: "/media/qr.mp4")))

            await fixture.control.showSceneOutsideTrail(.image(path: "/media/room.png"))
            runtime = try await fixture.registry.describe(context: fixture.session.context).runtime
            #expect(runtime.activeSource == (try CameraSource(kind: .image, path: "/media/room.png")))
        }
    }

    @Test("A scene Trail does not know reads as off")
    func foreignSceneReadsOff() async throws {
        try await withCameraFixture(target: .live(.other(sceneMode: "scenefile:/room.obj"))) { fixture in
            let runtime = try await fixture.registry.describe(context: fixture.session.context).runtime

            #expect(runtime.state == .off)
            #expect(runtime.activeSource == nil)
        }
    }

    @Test("The saved selection describes the scene only while the scene still matches it")
    func recordUsedOnlyWhenSceneModeMatches() async throws {
        try await withCameraFixture { fixture in
            let context = fixture.session.context
            let source = try CameraSource(kind: .webcam, webcamID: androidCameraBuiltInID, fit: .cover, mirror: false)
            _ = try await fixture.registry.setSource(
                CameraSourceSelection(source: source, applicationID: "com.example.camera"), context: context)
            var runtime = try await fixture.registry.describe(context: context).runtime
            #expect(runtime.applicationID == "com.example.camera")

            await fixture.control.showSceneOutsideTrail(.webcam(id: androidCameraDeskID))
            runtime = try await fixture.registry.describe(context: context).runtime

            #expect(runtime.activeSource?.webcamID == androidCameraDeskID)
            #expect(runtime.applicationID == nil)
        }
    }

    @Test("A new Session generation reads the same device truth and keeps the saved selection")
    func newSessionGenerationKeepsSelection() async throws {
        try await withCameraFixture { fixture in
            let source = try CameraSource(kind: .webcam, webcamID: androidCameraBuiltInID, fit: .cover, mirror: false)
            _ = try await fixture.registry.setSource(
                CameraSourceSelection(source: source, applicationID: "com.example.camera"),
                context: fixture.session.context)

            try await withAndroidCameraSessionFixture { second in
                let confirmation = try await fixture.registry.confirm(context: second.context)
                #expect(confirmation.confirmed)
                #expect(confirmation.runtime.activeSource == source)
                #expect(confirmation.runtime.applicationID == "com.example.camera")
            }
        }
    }

    // MARK: - Staged

    @Test("Staged set writes environment.ini and reports pending with the cold boot diagnostic")
    func stagedSetWritesFile() async throws {
        try await withCameraFixture(target: .staged(cameraBack: nil, scene: nil)) { fixture in
            let source = try CameraSource(kind: .webcam, webcamID: androidCameraDeskID, fit: .cover, mirror: false)

            let mutation = try await fixture.registry.setSource(
                CameraSourceSelection(source: source, applicationID: "com.example.camera"),
                context: fixture.session.context)

            #expect(mutation.report.current.state == .pending)
            #expect(mutation.report.current.activeSource == nil)
            #expect(mutation.report.current.pendingSource == source)
            #expect(mutation.report.current.applicationID == "com.example.camera")
            let diagnostic = try #require(mutation.report.current.diagnostic)
            #expect(diagnostic.code == "android_camera_cold_boot_required")
            #expect(diagnostic.fields.first { $0.key == "requiredFlag" }?.value == "-camera-back virtualscene")
            #expect(fixture.environmentFile.scene() == .webcam(id: androidCameraDeskID))
            let text = try String(contentsOf: fixture.environmentFile.url, encoding: .utf8)
            #expect(text.contains("scene.mode=webcam:\(androidCameraDeskID)"))
            #expect(await fixture.control.recordedSetEnvironments().isEmpty)
        }
    }

    @Test("Staged webcams resolve through the host camera inventory")
    func stagedWebcamUsesInventory() async throws {
        let inventory = AndroidCameraFixedInventory(entries: [
            HostCameraInventoryEntry(uniqueID: "INV-1", name: "Inventory Cam", kind: .builtIn),
            HostCameraInventoryEntry(uniqueID: "INV-2", name: "Second Cam", kind: .external),
        ])
        try await withCameraFixture(target: .staged(cameraBack: nil, scene: nil), inventory: inventory) { fixture in
            let cameras = try await fixture.registry.hostCameras(context: fixture.session.context)
            #expect(cameras == [
                AndroidEmulatorHostCamera(id: "INV-1", name: "Inventory Cam"),
                AndroidEmulatorHostCamera(id: "INV-2", name: "Second Cam"),
            ])
            #expect(await fixture.control.hostCameraCallCount() == 0)

            _ = try await fixture.registry.setSource(
                CameraSourceSelection(source: CameraSource(kind: .webcam, webcamID: "webcam1", mirror: false), applicationID: "com.example.camera"),
                context: fixture.session.context)
            #expect(fixture.environmentFile.scene() == .webcam(id: "INV-2"))
        }
    }

    @Test("Live host cameras come from the Emulator itself")
    func liveHostCamerasFromControl() async throws {
        try await withCameraFixture { fixture in
            let cameras = try await fixture.registry.hostCameras(context: fixture.session.context)

            #expect(cameras == androidCameraDefaultHostCameras())
            #expect(await fixture.control.hostCameraCallCount() == 1)
        }
    }

    @Test("Staged video waits for the cold boot like every other source")
    func stagedVideoIsPending() async throws {
        try await withCameraFixture(target: .staged(cameraBack: nil, scene: nil)) { fixture in
            let video = try fixture.videoSource()

            let mutation = try await fixture.registry.setSource(
                CameraSourceSelection(source: video, applicationID: "com.example.camera"), context: fixture.session.context)

            #expect(mutation.report.current.state == .pending)
            #expect(mutation.report.current.pendingSource == video)
            guard case let .video(staged) = fixture.environmentFile.scene() else {
                Issue.record("A staged video scene is expected")
                return
            }
            #expect(URL(fileURLWithPath: staged).lastPathComponent.hasPrefix("scene-video-"))
        }
    }

    @Test("A staged boot with its own webcam keeps it active while the next boot's scene waits")
    func stagedSetWhileForeignCameraBackActive() async throws {
        try await withCameraFixture(target: .staged(cameraBack: "webcam0", scene: nil)) { fixture in
            let before = try await fixture.registry.describe(context: fixture.session.context).runtime
            #expect(before.state == .active)
            #expect(before.activeSource == (try CameraSource(kind: .webcam, webcamID: "webcam0", fit: .cover, mirror: false)))
            // Nothing staged: the next Trail boot turns the camera off.
            #expect(before.diagnostic?.code == "android_camera_clear_requires_cold_boot")

            let video = try fixture.videoSource()
            let mutation = try await fixture.registry.setSource(
                CameraSourceSelection(source: video, applicationID: "com.example.camera"), context: fixture.session.context)

            #expect(mutation.report.current.state == .active)
            #expect(mutation.report.current.activeSource?.kind == .webcam)
            #expect(mutation.report.current.pendingSource == video)
            #expect(mutation.report.current.diagnostic?.code == "android_camera_switch_requires_cold_boot")
        }
    }

    @Test("Staged clear while the boot's own webcam shows stays active and asks for the cold boot")
    func stagedClearWhileWebcamShows() async throws {
        try await withCameraFixture(target: .staged(cameraBack: "webcam0", scene: .webcam(id: androidCameraBuiltInID))) {
            fixture in
            let mutation = try await fixture.registry.clear(context: fixture.session.context)

            #expect(mutation.report.current.state == .active)
            #expect(mutation.report.current.activeSource?.kind == .webcam)
            #expect(mutation.report.current.pendingSource == nil)
            // The daemon accepts a clear only as off or `_clear_requires_cold_boot`.
            #expect(mutation.report.current.diagnostic?.code == "android_camera_clear_requires_cold_boot")
            #expect(fixture.environmentFile.scene() == .off)
        }
    }

    @Test("Staged clear of a pending scene reads off without a diagnostic")
    func stagedClearOfPending() async throws {
        try await withCameraFixture(target: .staged(cameraBack: nil, scene: nil)) { fixture in
            _ = try await fixture.registry.setSource(
                CameraSourceSelection(source: CameraSource(kind: .webcam, mirror: false), applicationID: "com.example.camera"), context: fixture.session.context)

            let mutation = try await fixture.registry.clear(context: fixture.session.context)

            #expect(mutation.report.previous.state == .pending)
            #expect(mutation.report.current.state == .off)
            #expect(mutation.report.current.diagnostic == nil)
            #expect(fixture.environmentFile.scene() == .off)
        }
    }

    @Test("A pending source activates once the Emulator Trail booted shows it")
    func pendingBecomesActiveOnLiveBoot() async throws {
        try await withCameraFixture(target: .staged(cameraBack: nil, scene: nil)) { fixture in
            let source = try CameraSource(kind: .webcam, webcamID: androidCameraDeskID, fit: .cover, mirror: false)
            _ = try await fixture.registry.setSource(
                CameraSourceSelection(source: source, applicationID: "com.example.camera"),
                context: fixture.session.context)
            let before = try await fixture.registry.confirm(context: fixture.session.context)
            #expect(!before.confirmed)
            #expect(before.runtime.state == .pending)

            // Trail's cold boot comes up on the staged scene.
            await fixture.control.showSceneOutsideTrail(.webcam(id: androidCameraDeskID))
            fixture.locator.set(.live(control: fixture.control, environmentFile: fixture.environmentFile))
            let after = try await fixture.registry.confirm(context: fixture.session.context)

            #expect(after.confirmed)
            #expect(after.runtime.state == .active)
            #expect(after.runtime.activeSource == source)
            #expect(after.runtime.applicationID == "com.example.camera")
        }
    }

    // MARK: - Failures

    @Test("A failed setEnvironment saves no selection and leaves the camera as it was")
    func setEnvironmentFailureSavesNothing() async throws {
        try await withCameraFixture { fixture in
            await fixture.control.failNextSets()
            let context = fixture.session.context

            do {
                _ = try await fixture.registry.setSource(
                    CameraSourceSelection(source: CameraSource(kind: .webcam, webcamID: androidCameraBuiltInID, mirror: false), applicationID: "com.example.camera"),
                    context: context)
                Issue.record("A failing Emulator must fail the switch")
            } catch is AndroidCameraFakeControlFailure {
                // The Emulator's own failure propagates.
            }

            #expect(try fixture.selectionStore.load(for: context.deviceID) == nil)
            #expect(await fixture.control.shownScene() == .off)
            #expect(try await fixture.registry.describe(context: context).runtime.state == .off)
        }
    }

    @Test("A failed image switch keeps the previous scene image")
    func failedImageSwitchKeepsOldImage() async throws {
        try await withCameraFixture { fixture in
            let context = fixture.session.context
            let (black, _) = try fixture.imageSource(named: "black.png", background: .black)
            let (white, _) = try fixture.imageSource(named: "white.png", background: .white)
            _ = try await fixture.registry.setSource(CameraSourceSelection(source: black, applicationID: "com.example.camera"), context: context)
            let first = String(try #require(await fixture.control.recordedSceneModes().first).dropFirst(10))

            await fixture.control.failNextSets()
            do {
                _ = try await fixture.registry.setSource(CameraSourceSelection(source: white, applicationID: "com.example.camera"), context: context)
                Issue.record("The switch must fail")
            } catch is AndroidCameraFakeControlFailure {}

            #expect(FileManager.default.fileExists(atPath: first))
            #expect(await fixture.control.shownScene() == .image(path: first))
        }
    }

    @Test("An Emulator that shows another scene than requested is a protocol mismatch")
    func readBackMismatch() async throws {
        try await withCameraFixture { fixture in
            await fixture.control.reportInsteadOfRequested(.off)
            let context = fixture.session.context

            do {
                _ = try await fixture.registry.setSource(
                    CameraSourceSelection(source: CameraSource(kind: .webcam, webcamID: androidCameraBuiltInID, mirror: false), applicationID: "com.example.camera"),
                    context: context)
                Issue.record("A read-back mismatch must throw")
            } catch let error as TrailError {
                #expect(error.code == .protocolMismatch)
                #expect(error.retryable)
                #expect(error.details.first { $0.key == "requested" }?.value == "webcam:\(androidCameraBuiltInID)")
                #expect(error.details.first { $0.key == "shown" }?.value == "color:#000000")
            }
            #expect(try fixture.selectionStore.load(for: context.deviceID) == nil)
        }
    }

    // MARK: - Restart / release / stale

    @Test("Restart on a live Emulator re-sends the current scene")
    func liveRestartResendsScene() async throws {
        try await withCameraFixture { fixture in
            let context = fixture.session.context
            _ = try await fixture.registry.setSource(
                CameraSourceSelection(source: CameraSource(kind: .webcam, webcamID: androidCameraDeskID, mirror: false), applicationID: "com.example.camera"),
                context: context)

            let mutation = try await fixture.registry.restart(context: context)

            #expect(mutation.report.operation == .restartRuntime)
            #expect(mutation.report.disposition == .unchanged)
            #expect(mutation.report.current.state == .active)
            let modes = await fixture.control.recordedSceneModes()
            #expect(modes == ["webcam:\(androidCameraDeskID)", "webcam:\(androidCameraDeskID)"])
        }
    }

    @Test("Restart on a staged Emulator needs the user-approved cold boot")
    func stagedRestartRequiresColdBoot() async throws {
        try await withCameraFixture(target: .staged(cameraBack: nil, scene: nil)) { fixture in
            do {
                _ = try await fixture.registry.restart(context: fixture.session.context)
                Issue.record("A staged Emulator cannot restart its camera live")
            } catch let error as TrailError {
                #expect(error.code == .capabilityUnavailable)
                #expect(error.retryable)
                #expect(error.details.first { $0.key == "reason" }?.value == "cold_boot_required")
                #expect(error.details.first { $0.key == "requiredFlag" }?.value == "-camera-back virtualscene")
                #expect(
                    error.details.first { $0.key == "deviceId" }?.value
                        == fixture.session.context.deviceID.rawValue)
            }
            #expect(await fixture.control.recordedSetEnvironments().isEmpty)
        }
    }

    @Test("Release leaves the source as it is and calls nothing on the Emulator")
    func releaseIsUnchanged() async throws {
        try await withCameraFixture { fixture in
            let context = fixture.session.context
            _ = try await fixture.registry.setSource(
                CameraSourceSelection(source: CameraSource(kind: .webcam, webcamID: androidCameraDeskID, mirror: false), applicationID: "com.example.camera"),
                context: context)

            let mutation = try await fixture.registry.release(context: context)

            #expect(mutation.report.operation == .releaseRuntime)
            #expect(mutation.report.disposition == .unchanged)
            #expect(mutation.report.previous == mutation.report.current)
            #expect(mutation.report.current.state == .active)
            #expect(await fixture.control.recordedSceneModes().count == 1)
        }
    }

    @Test("Health reports the grounded state")
    func healthIsGrounded() async throws {
        try await withCameraFixture { fixture in
            let health = try await fixture.registry.health(context: fixture.session.context)

            #expect(health.healthy)
            #expect(health.runtime.state == .off)
        }
    }

    @Test("A suspended stale Session cannot overwrite a newer owner after the device read")
    func staleSuspendedGroundingCannotOverwriteNewOwner() async throws {
        try await withCameraAsyncSandbox { directory in
            try await withAndroidCameraSessionFixture { oldSession in
                try await withAndroidCameraSessionFixture { newSession in
                    let barrier = AndroidCameraBarrierControl()
                    let locator = AndroidCameraFakeLocator(
                        .live(control: barrier, environmentFile: AndroidEmulatorEnvironmentFile(avdDirectory: directory)))
                    let registry = AndroidCameraRegistry(
                        storage: try sandboxedCameraStorage(directory), locator: locator)

                    let oldContext = oldSession.context
                    let newContext = newSession.context
                    try #require(
                        oldContext.sessionID != newContext.sessionID
                            || oldContext.generation != newContext.generation)
                    let oldGrounding = Task { try await registry.describe(context: oldContext) }
                    await barrier.waitForInvocationCount(1)
                    let newGrounding = Task { try await registry.describe(context: newContext) }
                    await barrier.waitForInvocationCount(2)

                    try #require(await barrier.resumeInvocation(1, scene: .webcam(id: androidCameraBuiltInID)))
                    let description = try await newGrounding.value
                    #expect(description.runtime.state == .active)

                    try #require(await barrier.resumeInvocation(0, scene: .off))
                    do {
                        _ = try await oldGrounding.value
                        Issue.record("The superseded Session grounding unexpectedly succeeded")
                    } catch let error as TrailError {
                        #expect(error.code == .sessionStale)
                    }
                }
            }
        }
    }

    // MARK: - Preview

    @Test("Preview returns the composed image and a positive scaled safe area")
    func previewsInjectedSource() async throws {
        try await withCameraFixture { fixture in
            let (source, _) = try fixture.imageSource(named: "input.png", background: .black)
            _ = try await fixture.registry.setSource(
                CameraSourceSelection(source: source, applicationID: "com.example.camera"), context: fixture.session.context)

            let payload = try await fixture.registry.preview(
                CameraPreviewRequest(maxWidth: 1), context: fixture.session.context)
            let frame = try #require(payload.frame)

            #expect(frame.format == .png)
            #expect(frame.origin == .injectedSource)
            #expect(frame.width == 1)
            #expect(frame.height == 1)
            #expect(frame.safeArea.width == 1)
            #expect(frame.safeArea.height == 1)

            let full = try await fixture.registry.preview(CameraPreviewRequest(), context: fixture.session.context)
            #expect(full.frame?.width == androidCameraTestCanvas.width)
            #expect(full.frame?.height == androidCameraTestCanvas.height)
        }
    }

    @Test("A staged image previews while pending")
    func previewsPendingImage() async throws {
        try await withCameraFixture(target: .staged(cameraBack: nil, scene: nil)) { fixture in
            let (source, _) = try fixture.imageSource(named: "input.png", background: .black)
            _ = try await fixture.registry.setSource(
                CameraSourceSelection(source: source, applicationID: "com.example.camera"), context: fixture.session.context)

            let payload = try await fixture.registry.preview(CameraPreviewRequest(), context: fixture.session.context)

            #expect(payload.frame?.width == androidCameraTestCanvas.width)
        }
    }

    @Test("A video previews its prepared first frame at the canvas size")
    func videoPreviewIsPoster() async throws {
        try await withCameraFixture { fixture in
            _ = try await fixture.registry.setSource(
                CameraSourceSelection(source: fixture.videoSource(), applicationID: "com.example.camera"),
                context: fixture.session.context)

            let payload = try await fixture.registry.preview(CameraPreviewRequest(), context: fixture.session.context)
            let frame = try #require(payload.frame)

            #expect(frame.width == androidCameraTestCanvas.width)
            #expect(frame.height == androidCameraTestCanvas.height)
            #expect(frame.safeArea.width == androidCameraTestCanvas.safeArea.width)
            #expect(await fixture.videoPreparer.posterPaths() == [await fixture.preparedVideoPath()].compactMap { $0 })
        }
    }

    @Test("A webcam source has no frame Trail holds")
    func nonImagePreviewIsNil() async throws {
        try await withCameraFixture { fixture in
            _ = try await fixture.registry.setSource(
                CameraSourceSelection(source: CameraSource(kind: .webcam, mirror: false), applicationID: "com.example.camera"), context: fixture.session.context)

            let payload = try await fixture.registry.preview(CameraPreviewRequest(), context: fixture.session.context)

            #expect(payload.frame == nil)
        }
    }

    @Test("Raw preview rejects a PNG whose compressed payload is corrupt")
    func rawPreviewValidatesCompressedPayload() async throws {
        try await withCameraFixture { fixture in
            let (source, _) = try fixture.imageSource(named: "input.png", background: .black)
            _ = try await fixture.registry.setSource(
                CameraSourceSelection(source: source, applicationID: "com.example.camera"), context: fixture.session.context)
            let sourceURL = try await fixture.registry.sourceURL(for: fixture.session.context.deviceID)
            var png = try AndroidCameraPNG.solid(canvas: androidCameraTestCanvas)
            let idat = try #require(png.range(of: Data("IDAT".utf8)))
            let corruptIndex = idat.upperBound
            try #require(corruptIndex < png.endIndex)
            png[corruptIndex] = png[corruptIndex] ^ 0xFF
            try png.write(to: sourceURL, options: .atomic)

            do {
                _ = try await fixture.registry.preview(CameraPreviewRequest(), context: fixture.session.context)
                Issue.record("Preview returned corrupt PNG bytes across the tool boundary")
            } catch let error as TrailError {
                #expect(error.code == .invalidArgument)
                #expect(error.details.first { $0.key == "reason" }?.value == "png_decode_failed")
            }
        }
    }

    @Test("Preview before any image exists returns nil")
    func missingPreviewIsNil() async throws {
        try await withCameraFixture { fixture in
            let payload = try await fixture.registry.preview(CameraPreviewRequest(), context: fixture.session.context)

            #expect(payload.frame == nil)
        }
    }

    @Test("JPEG preview remains a typed unavailable format")
    func jpegPreviewIsUnavailable() async throws {
        try await withCameraFixture { fixture in
            do {
                _ = try await fixture.registry.preview(
                    CameraPreviewRequest(format: .jpeg), context: fixture.session.context)
                Issue.record("Android Camera must not report a JPEG it cannot produce")
            } catch let error as TrailError {
                #expect(error.code == .capabilityUnavailable)
                #expect(error.details.first { $0.key == "format" }?.value == "jpeg")
            }
        }
    }
}

// MARK: - Fixture

enum CameraFixtureTarget {
    /// Booted by Trail: the control shows `scene`.
    case live(AndroidEmulatorCameraScene)
    /// Not running, or not booted by Trail: `scene` is what `environment.ini` holds.
    case staged(cameraBack: String?, scene: AndroidEmulatorCameraScene?)
}

struct CameraRegistryFixture {
    let directory: URL
    let session: AndroidCameraSessionFixture
    let control: AndroidCameraFakeControl
    let locator: AndroidCameraFakeLocator
    let environmentFile: AndroidEmulatorEnvironmentFile
    let storage: AndroidCameraStorage
    let registry: AndroidCameraRegistry
    let videoPreparer: AndroidCameraFakeVideoPreparer

    var selectionStore: AndroidCameraSelectionStore {
        AndroidCameraSelectionStore(dataDirectory: storage.dataDirectory)
    }

    /// Writes a solid PNG and returns the image source reading it.
    func imageSource(
        named name: String,
        background: AndroidCameraCanvas.Background
    ) throws -> (CameraSource, URL) {
        let url = directory.appendingPathComponent(name)
        try AndroidCameraPNG.solid(
            canvas: AndroidCameraCanvas(width: 8, height: 8, background: background)
        ).write(to: url)
        return (try CameraSource(kind: .image, path: url.path), url)
    }

    func videoSource(fit: CameraSourceFit = .contain) throws -> CameraSource {
        let url = directory.appendingPathComponent("clip.mp4")
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data([0, 1, 2]).write(to: url)
        }
        return try CameraSource(kind: .video, path: url.path, fit: fit)
    }

    /// The prepared video the Emulator scene reads, from the last `setEnvironment`.
    func preparedVideoPath() async -> String? {
        guard let mode = await control.recordedSceneModes().last, mode.hasPrefix("videofile:") else { return nil }
        return String(mode.dropFirst("videofile:".count))
    }
}

/// Storage on the small test canvas: Debug swift-png makes full-size 640×480 PNGs cost seconds, and
/// the canvas size is not what these tests are about (see `AndroidCameraGeometryTests`).
func sandboxedCameraStorage(_ directory: URL) throws -> AndroidCameraStorage {
    try AndroidCameraStorage(
        dataDirectory: directory,
        canvas: androidCameraTestCanvas,
        interopRoot: directory.appendingPathComponent("interop", isDirectory: true)
    )
}

func withCameraFixture(
    target: CameraFixtureTarget = .live(.off),
    hostCameras: [AndroidEmulatorHostCamera] = androidCameraDefaultHostCameras(),
    inventory: (any HostCameraInventory)? = nil,
    _ body: (CameraRegistryFixture) async throws -> Void
) async throws {
    try await withCameraAsyncSandbox { directory in
        try await withAndroidCameraSessionFixture { session in
            let avdDirectory = directory.appendingPathComponent("avd", isDirectory: true)
            try FileManager.default.createDirectory(at: avdDirectory, withIntermediateDirectories: true)
            let environmentFile = AndroidEmulatorEnvironmentFile(avdDirectory: avdDirectory)
            let scene: AndroidEmulatorCameraScene
            let resolved: AndroidCameraEmulatorTarget
            let control: AndroidCameraFakeControl
            switch target {
            case let .live(shown):
                scene = shown
                control = AndroidCameraFakeControl(scene: shown, hostCameras: hostCameras)
                resolved = .live(control: control, environmentFile: environmentFile)
            case let .staged(cameraBack, staged):
                scene = staged ?? .off
                control = AndroidCameraFakeControl(scene: scene, hostCameras: hostCameras)
                if let staged { try environmentFile.write(staged) }
                resolved = .staged(cameraBack: cameraBack, environmentFile: environmentFile)
            }
            _ = scene
            let locator = AndroidCameraFakeLocator(resolved)
            let storage = try sandboxedCameraStorage(directory)
            let videoPreparer = AndroidCameraFakeVideoPreparer()
            let registry = AndroidCameraRegistry(
                storage: storage, locator: locator,
                hostCameraInventory: androidCameraInventory(matching: hostCameras, target: target, explicit: inventory),
                videoPreparer: videoPreparer)
            let fixture = CameraRegistryFixture(
                directory: directory,
                session: session,
                control: control,
                locator: locator,
                environmentFile: environmentFile,
                storage: storage,
                registry: registry,
                videoPreparer: videoPreparer
            )
            try await body(fixture)
        }
    }
}
