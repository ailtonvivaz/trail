import Foundation
import Testing
@testable import TrailDesktop

@Suite("Development build worktree")
struct DesktopWorktreeTests {
    @Test("A daemon inside an app bundle points at that bundle")
    func appBundle() {
        #expect(DesktopWorktree.appBundlePath(
            containing: "/Users/me/Library/Developer/Xcode/DerivedData/TrailDesktop-x/Build/Products/Debug/Trail.app/Contents/MacOS/traild"
        ) == "/Users/me/Library/Developer/Xcode/DerivedData/TrailDesktop-x/Build/Products/Debug/Trail.app")
        #expect(DesktopWorktree.appBundlePath(containing: "/usr/local/bin/traild") == nil)
    }

    @Test("A SwiftPM daemon names the worktree that holds Executables/.build")
    func swiftPM() {
        #expect(DesktopWorktree.swiftPMWorktree(
            ofExecutable: "/Users/me/orca/workspaces/Trail/screen-reader/Executables/.build/arm64-apple-macosx/debug/traild"
        ) == "screen-reader")
        #expect(DesktopWorktree.swiftPMWorktree(ofExecutable: "/opt/trail/.build/debug/traild") == nil)
        #expect(DesktopWorktree.swiftPMWorktree(ofExecutable: "/w/a/.build/debug/traild") == nil)
        #expect(DesktopWorktree.name(ofExecutable: "/Applications/Trail.app/Contents/MacOS/traild") == nil)
    }

    @Test("The Desktop names itself by the Mac, plus the worktree in a development build")
    func clientName() {
        #expect(DesktopWorktree.clientName(macName: "Ada's MacBook Pro", worktree: nil) == "Ada's MacBook Pro")
        #expect(DesktopWorktree.clientName(macName: "Ada's MacBook Pro", worktree: "lane") == "Ada's MacBook Pro · lane")
        #expect(DesktopWorktree.clientName(macName: " ", worktree: "lane") == "Trail · lane")
        #expect(DesktopWorktree.clientName(macName: nil, worktree: nil) == "Trail Desktop")
        // A long Mac name is shortened, never the slug.
        let long = DesktopWorktree.clientName(macName: String(repeating: "é", count: 60), worktree: "remote-presence-name")
        #expect(long.hasSuffix(" · remote-presence-name"))
        #expect(long.utf8.count <= DesktopWorktree.maximumNameBytes)
    }
}
