import Foundation
import Testing
@testable import TrailMedia

/// Which 3D model a device is drawn on, and how its pictures turn onto that model's panels.
@Suite("Fold device model")
struct FoldDeviceModelTests {
    @Test("One Android display records both screens at stream resolution, including a return to the inner panel")
    func foldVideoSharedDisplay() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let events = """
        {"t":0,"kind":"geometry","geometry":{"display":{"panelCount":2,"posture":"unfolded","nativePixelSize":{"width":2076,"height":2152}}}}
        {"t":1,"kind":"geometry","geometry":{"display":{"panelCount":2,"posture":"folded","nativePixelSize":{"width":1080,"height":2424}}}}
        """
        try events.write(to: file, atomically: true, encoding: .utf8)
        let timeline = VideoTimeline.read(file)
        try FileManager.default.removeItem(at: file)
        let segments: [VideoSource.Segment] = [
            .init(file: "3.mp4", panel: "panel-0", startMilliseconds: 200, width: 1600, height: 1542),
            .init(file: "1.mp4", panel: "panel-0", startMilliseconds: 0, width: 1542, height: 1600),
            .init(file: "2.mp4", panel: "panel-0", startMilliseconds: 100, width: 712, height: 1600),
            .init(file: "other.mp4", panel: "panel-0", startMilliseconds: 300, width: 900, height: 1600),
        ]
        #expect(timeline.segments(segments, on: .inner).map(\.file) == ["1.mp4", "3.mp4"])
        #expect(timeline.segments(segments, on: .cover).map(\.file) == ["2.mp4"])
    }

    @Test("Native and rotated Duo pictures stay on their own panels")
    func foldVideoNativePanels() {
        var timeline = VideoTimeline.still(panel: .inner, contentRotation: 1, holding: "portrait", hingeAngle: 180)
        timeline.nativeSizes = [.inner: (2007, 2853), .cover: (1398, 2034)]
        let segments: [VideoSource.Segment] = [
            .init(file: "inner.mp4", panel: "panel-3", startMilliseconds: 0, width: 2853, height: 2007),
            .init(file: "cover.mp4", panel: "panel-1", startMilliseconds: 100, width: 1398, height: 2034),
        ]
        #expect(timeline.segments(segments, on: .inner) == [segments[0]])
        #expect(timeline.segments(segments, on: .cover) == [segments[1]])
    }

    @Test("The hardware model picks the 3D model; any other device has none (2D, never an approximation)")
    func hardwareModelMapping() {
        #expect(FoldDeviceModel(hardwareModel: "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo") == .iPhoneDuo)
        #expect(FoldDeviceModel(hardwareModel: "pixel_9_pro_fold") == .pixel9ProFold)
        #expect(FoldDeviceModel(hardwareModel: "pixel_fold") == .pixelFold)
        #expect(FoldDeviceModel(hardwareModel: "pixel_10_pro_fold") == .pixel10ProFold)
        #expect(FoldDeviceModel(hardwareModel: "7.6in Foldable") == nil)
        #expect(FoldDeviceModel(hardwareModel: "pixel_8") == nil)
        #expect(FoldDeviceModel(hardwareModel: "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro") == nil)
        #expect(FoldDeviceModel(hardwareModel: nil) == nil)
    }

    /// Measured on the Pixel Fold open: portrait ROTATION_0 → contentRotation 0,
    /// landscapeLeft ROTATION_90 → 3, landscapeRight ROTATION_270 → 1; the stream frame is
    /// upright (2152×2076 on its side), the native buffer always 2076×2152.
    @Test("Pixel Fold held on its side: the upright frame turns onto the inner panel once, the right way")
    func pixelInnerLandscape() {
        let left = ScreenContentRotation.counterClockwise90
        let right = ScreenContentRotation.clockwise90
        #expect(FoldPresentation.textureRotation(panel: .inner, contentRotation: left, device: .pixel9ProFold) == .clockwise90)
        #expect(FoldPresentation.interfaceOrientation(panel: .inner, contentRotation: left, device: .pixel9ProFold) == "landscapeLeft")
        #expect(FoldPresentation.textureRotation(panel: .inner, contentRotation: right, device: .pixel9ProFold) == .counterClockwise90)
        #expect(FoldPresentation.interfaceOrientation(panel: .inner, contentRotation: right, device: .pixel9ProFold) == "landscapeRight")
        // The upright 2152×2076 frame turned a quarter is the native 2076×2152 the model's
        // texture is laid out in (hinge vertical at x = 1038).
        #expect(FoldPresentation.textureRotation(panel: .inner, contentRotation: left, device: .pixel9ProFold).swapsAxes)
    }

    @Test("Pixel Fold: the model's roll undoes the texture's turn, so the screen reads upright held any way")
    func pixelReadsUprightHeldAnyWay() {
        let orientations: [(contentRotation: ScreenContentRotation, holding: String)] = [
            (.none, "portrait"),
            (.counterClockwise90, "landscapeLeft"),
            (.clockwise180, "portraitUpsideDown"),
            (.clockwise90, "landscapeRight"),
        ]
        for panel in [FoldPanel.inner, .cover] {
            for (contentRotation, holding) in orientations {
                let texture = FoldPresentation.textureRotation(panel: panel, contentRotation: contentRotation, device: .pixel9ProFold)
                #expect(FoldPresentation.interfaceOrientation(panel: panel, contentRotation: contentRotation, device: .pixel9ProFold) == holding)
                // The frame turns `texture` clockwise onto the panel; the model holding the
                // device turns it back counterclockwise by the held orientation's angle.
                let roll = Int((FoldSceneRotation.screenAngle(holding) ?? 0) / 90)
                #expect(((texture.rawValue - roll) % 4 + 4) % 4 == 0, "panel=\(panel) holding=\(holding)")
            }
        }
    }

    @Test("A recorded Pixel picture turns by its reported rotation, never by its shape")
    func pixelPictureRotation() {
        // Upright landscape (2152×2076): the Duo's shape rule would call it a laid-out inner panel.
        #expect(FoldPresentation.pictureRotation(
            panel: .inner, width: 2_152, height: 2_076, reportedContentRotation: .counterClockwise90, device: .pixel9ProFold
        ) == .clockwise90)
        #expect(FoldPresentation.pictureRotation(
            panel: .inner, width: 2_152, height: 2_076, reportedContentRotation: .clockwise90, device: .pixel9ProFold
        ) == .counterClockwise90)
        #expect(FoldPresentation.pictureRotation(
            panel: .inner, width: 2_076, height: 2_152, reportedContentRotation: ScreenContentRotation.none, device: .pixel9ProFold
        ) == ScreenContentRotation.none)
        #expect(FoldPresentation.pictureRotation(
            panel: .cover, width: 1_080, height: 2_424, reportedContentRotation: nil, device: .pixel9ProFold
        ) == ScreenContentRotation.none)
    }

    @Test("A Duo picture is still told by its shape: landscape is the inner panel laid out upright")
    func duoPictureRotation() {
        #expect(FoldPresentation.pictureRotation(
            panel: .inner, width: 2_000, height: 1_400, reportedContentRotation: nil, device: .iPhoneDuo
        ) == ScreenContentRotation.none)
        #expect(FoldPresentation.pictureRotation(
            panel: .inner, width: 1_400, height: 2_000, reportedContentRotation: .clockwise90, device: .iPhoneDuo
        ) == .clockwise90)
    }

    @Test("A Duo's live frame under an upside-down interface is its native buffer; an Android frame stays upright")
    func duoHalfTurnedFrame() {
        let turns: [ScreenContentRotation] = [.none, .clockwise90, .clockwise180, .counterClockwise90]
        #expect(turns.filter { FoldPresentation.pictureIsHalfTurned(contentRotation: $0, device: .iPhoneDuo) } == [.clockwise180])
        #expect(turns.allSatisfy { !FoldPresentation.pictureIsHalfTurned(contentRotation: $0, device: .pixel9ProFold) })
    }

    @Test("A video's panel keeps the rotation it last reported")
    func timelineContentRotation() {
        var timeline = VideoTimeline.still(panel: .inner, contentRotation: 0, holding: "portrait", hingeAngle: 180)
        timeline.lits = [
            .init(t: 0, panel: .inner, contentRotation: 0, holding: "portrait"),
            .init(t: 10, panel: .inner, contentRotation: 3, holding: "landscapeLeft"),
            .init(t: 20, panel: .cover, contentRotation: 0, holding: "portrait"),
        ]
        #expect(timeline.contentRotation(of: .inner, at: 5) == ScreenContentRotation.none)
        #expect(timeline.contentRotation(of: .inner, at: 25) == .counterClockwise90)
        #expect(timeline.contentRotation(of: .cover, at: 5) == ScreenContentRotation.none)
        timeline.lits = []
        #expect(timeline.contentRotation(of: .inner, at: 0) == nil)
    }

    @Test("A frame pictures the panel at its own size or downscaled to the same shape, never the other panel")
    func frameMatchesPanelShape() {
        // iPhone Duo: the native buffer itself.
        #expect(FoldPresentation.frame(width: 1080, height: 2424, pictures: 1080, 2424))
        // Pixel 9 Pro Fold through scrcpy (long side capped at 1600, short side to a block of 8).
        #expect(FoldPresentation.frame(width: 712, height: 1600, pictures: 1080, 2424))
        #expect(FoldPresentation.frame(width: 1544, height: 1600, pictures: 2076, 2152))
        #expect(FoldPresentation.frame(width: 1600, height: 1544, pictures: 2152, 2076))
        // The other panel, a quarter-turned buffer, or a bigger frame is not this panel.
        #expect(!FoldPresentation.frame(width: 712, height: 1600, pictures: 2076, 2152))
        #expect(!FoldPresentation.frame(width: 1544, height: 1600, pictures: 1080, 2424))
        #expect(!FoldPresentation.frame(width: 1600, height: 712, pictures: 1080, 2424))
        #expect(!FoldPresentation.frame(width: 2160, height: 4848, pictures: 1080, 2424))
        #expect(!FoldPresentation.frame(width: 0, height: 0, pictures: 1080, 2424))
    }

    @Test("The daemon reads the Mac's appearance as the system sets it (never Light by a refused suite)")
    func systemAppearance() {
        let expected: FoldShellColor = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" ? .dark : .light
        #expect(FoldShellColor.system == expected)
    }

    @Test("A stopped device rests in the posture it boots in: the Duo closed, an Android fold from its AVD")
    func bootPanel() {
        #expect(FoldDeviceModel.iPhoneDuo.bootPanel == .cover)
        for model in [FoldDeviceModel.pixelFold, .pixel9ProFold, .pixel10ProFold] {
            #expect(model.bootPanel == nil)
        }
    }
}
