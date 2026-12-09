import Testing
@testable import TrailMirror

@Suite("Mirror Picture in Picture rules")
struct MirrorPictureInPictureRulesTests {
    @Test(
        "The system starts it by itself only with the setting on, a live picture and no turn by the app",
        arguments: [
            (true, true, false, true),
            (true, false, false, false),
            (false, true, false, false),
            (false, false, false, false),
            (true, true, true, false),
        ]
    )
    func automaticStart(startsAutomatically: Bool, isLive: Bool, isTurned: Bool, expected: Bool) {
        #expect(
            MirrorPictureInPictureRules.canStartAutomatically(
                startsAutomatically: startsAutomatically,
                isLive: isLive,
                pictureIsTurned: isTurned
            ) == expected
        )
    }
}

@Suite("Mirror Picture in Picture scene rules")
struct MirrorPictureInPictureSceneRulesTests {
    private typealias Rules = MirrorPictureInPictureRules

    @Test("An iPad scene opens the window only when fullscreen; an iPhone is unchanged")
    func sceneAllowsWindow() {
        #expect(Rules.sceneAllowsWindow(isPad: true, sceneIsFullScreen: true))
        #expect(!Rules.sceneAllowsWindow(isPad: true, sceneIsFullScreen: false))
        #expect(Rules.sceneAllowsWindow(isPad: false, sceneIsFullScreen: true))
        #expect(Rules.sceneAllowsWindow(isPad: false, sceneIsFullScreen: false))
    }

    @Test("A windowed iPad cannot start automatically even with everything else right")
    func windowedPadDoesNotStart() {
        let pad = { (full: Bool) in
            Rules.canStartAutomatically(
                startsAutomatically: true,
                isLive: true,
                pictureIsTurned: false,
                sceneAllowsWindow: Rules.sceneAllowsWindow(isPad: true, sceneIsFullScreen: full)
            )
        }
        #expect(pad(true))
        #expect(!pad(false))
        #expect(Rules.canStartAutomatically(
            startsAutomatically: true, isLive: true, pictureIsTurned: false,
            sceneAllowsWindow: Rules.sceneAllowsWindow(isPad: false, sceneIsFullScreen: false)
        ))
    }

    @Test(
        "Fullscreen means the scene is as large as the screen",
        arguments: [
            (1024.0, 1366.0, 1024.0, 1366.0, true),
            (1024.5, 1366.0, 1024.0, 1366.0, true),
            (678.0, 1366.0, 1024.0, 1366.0, false),
            (1024.0, 800.0, 1024.0, 1366.0, false),
            (820.0, 1000.0, 1024.0, 1366.0, false),
        ]
    )
    func fullScreen(sw: Double, sh: Double, w: Double, h: Double, expected: Bool) {
        #expect(Rules.sceneIsFullScreen(sceneWidth: sw, sceneHeight: sh, screenWidth: w, screenHeight: h) == expected)
    }
}

@Suite("Mirror Picture in Picture stream lifecycle rules")
struct MirrorPictureInPictureLifecycleRulesTests {
    private typealias Rules = MirrorPictureInPictureRules

    @Test("In the background an open, playing window keeps the stream")
    func openWindowKeeps() {
        #expect(Rules.backgroundDecision(isActive: true, isPaused: false, canStartAutomatically: true) == .keep)
        #expect(Rules.backgroundDecision(isActive: true, isPaused: false, canStartAutomatically: false) == .keep)
    }

    @Test("A paused window does not keep the stream")
    func pausedWindowEnds() {
        #expect(Rules.backgroundDecision(isActive: true, isPaused: true, canStartAutomatically: true) == .end)
    }

    @Test("No window yet: wait only if the system may start one")
    func waitsOnlyWhenItMayStart() {
        #expect(Rules.backgroundDecision(isActive: false, isPaused: false, canStartAutomatically: true) == .wait)
        #expect(Rules.backgroundDecision(isActive: false, isPaused: false, canStartAutomatically: false) == .end)
    }

    @Test("The stream is wanted in the foreground, or in the background for a playing window, with a viewer")
    func streamIsWanted() {
        #expect(Rules.streamIsWanted(inBackground: false, pictureInPictureActive: false, pictureInPicturePaused: false, viewerCount: 1))
        #expect(!Rules.streamIsWanted(inBackground: false, pictureInPictureActive: false, pictureInPicturePaused: false, viewerCount: 0))
        #expect(!Rules.streamIsWanted(inBackground: true, pictureInPictureActive: false, pictureInPicturePaused: false, viewerCount: 1))
        #expect(Rules.streamIsWanted(inBackground: true, pictureInPictureActive: true, pictureInPicturePaused: false, viewerCount: 1))
        #expect(!Rules.streamIsWanted(inBackground: true, pictureInPictureActive: true, pictureInPicturePaused: true, viewerCount: 1))
        #expect(!Rules.streamIsWanted(inBackground: true, pictureInPictureActive: true, pictureInPicturePaused: false, viewerCount: 0))
    }

    @Test("A live picture needs the link, the Mac, a running device and control; a foldable's too")
    func isLive() {
        func live(link: Bool = true, host: Bool = true, active: Bool = true, held: Bool = false) -> Bool {
            Rules.isLive(linkIsLive: link, hostIsUp: host, deviceIsActive: active, heldByAnotherTrail: held)
        }
        #expect(live())
        #expect(!live(link: false))
        #expect(!live(host: false))
        #expect(!live(active: false))
        #expect(!live(held: true))
    }
}
