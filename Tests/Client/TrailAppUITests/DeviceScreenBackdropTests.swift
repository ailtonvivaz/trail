import CoreGraphics
import Testing
@testable import TrailAppUI

/// Guard for the rule "the mirror never shows a black rectangle without the shell": every state without a picture paints dark only inside a shell.
@Suite("Device screen backdrop")
struct DeviceScreenBackdropTests {
    @Test("Without a shell nothing is painted, in every state")
    func noShellPaintsNothing() {
        // In use by another Trail, Session opening, reconnecting, stream failed, stopped, booting:
        // live or not, with or without a picture, a device without shell artwork shows the canvas.
        for isLive in [true, false] {
            for hasPresentedFrame in [true, false] {
                #expect(DeviceScreenBackdrop.resolve(
                    isLive: isLive,
                    hasShell: false,
                    hasPresentedFrame: hasPresentedFrame
                ) == .canvas)
            }
        }
    }

    @Test("Inside a shell the screen is dark until it draws")
    func shellScreenIsDark() {
        #expect(DeviceScreenBackdrop.resolve(isLive: true, hasShell: true, hasPresentedFrame: false) == .awaitingPicture)
        #expect(DeviceScreenBackdrop.resolve(isLive: true, hasShell: true, hasPresentedFrame: true) == .canvas)
        #expect(DeviceScreenBackdrop.resolve(isLive: false, hasShell: true, hasPresentedFrame: false) == .notRunning)
    }

    @Test("A screen-wide cover never spans the canvas without a shell")
    func coverStaysOnScreen() {
        let viewport = CGRect(x: 0, y: 0, width: 900, height: 620)
        let picture = CGRect(x: 300, y: 0, width: 300, height: 620)

        #expect(DeviceScreenBackdrop.screenRect(hasShell: true, viewport: viewport, picture: picture) == viewport)
        #expect(DeviceScreenBackdrop.screenRect(hasShell: false, viewport: viewport, picture: picture) == picture)
        #expect(DeviceScreenBackdrop.screenRect(hasShell: false, viewport: viewport, picture: nil) == nil)
    }
}
