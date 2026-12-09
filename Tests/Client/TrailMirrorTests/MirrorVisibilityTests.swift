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
