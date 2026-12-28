import Foundation
import Testing
@testable import TrailMirror

@MainActor
struct MirrorVisibilityTests {
    @Test("Only the last visible surface can pause the stream")
    func pauseAfterLastSurface() async {
        var changes: [MirrorHiddenReason?] = []
        let visibility = MirrorVisibility(grace: .zero) { changes.append($0) }
        let mainWindow = UUID()
        let detachedWindow = UUID()

        visibility.update(mainWindow, hidden: .windowOccluded)
        #expect(changes.isEmpty)
        visibility.update(mainWindow, hidden: nil)
        visibility.update(detachedWindow, hidden: nil)
        visibility.update(mainWindow, hidden: .windowOccluded)
        await visibility.waitForPause()
        #expect(changes == [nil])

        visibility.update(detachedWindow, hidden: .windowMinimized)
        await visibility.waitForPause()
        #expect(changes == [nil, .windowMinimized])
        #expect(!visibility.wantsVideo)

        visibility.update(mainWindow, hidden: nil)
        #expect(changes == [nil, .windowMinimized, nil])
    }

    @Test("The stream serves the most demanding visible surface")
    func rateAcrossSurfaces() {
        let visibility = MirrorVisibility(grace: .zero) { _ in }
        let card = UUID()
        let expanded = UUID()

        visibility.update(card, hidden: nil, maximumFramesPerSecond: 1)
        #expect(visibility.maximumFramesPerSecond == 1)
        visibility.update(expanded, hidden: nil, maximumFramesPerSecond: 30)
        #expect(visibility.maximumFramesPerSecond == 30)
        visibility.update(expanded, hidden: nil)
        #expect(visibility.maximumFramesPerSecond == nil)
        visibility.update(expanded, hidden: .surfaceRemoved)
        #expect(visibility.maximumFramesPerSecond == 1)
    }

    @Test("A replacement surface cancels a pending pause")
    func replaceSurfaceDuringGrace() async {
        var changes: [MirrorHiddenReason?] = []
        let visibility = MirrorVisibility(grace: .zero) { changes.append($0) }
        let first = UUID()
        let replacement = UUID()

        visibility.update(first, hidden: nil)
        visibility.update(first, hidden: .surfaceRemoved)
        visibility.update(replacement, hidden: nil)
        await visibility.waitForPause()

        #expect(visibility.wantsVideo)
        #expect(changes == [nil])
        visibility.update(replacement, hidden: .sceneInactive)
        await visibility.waitForPause()
        #expect(changes == [nil, .sceneInactive])
    }
}
