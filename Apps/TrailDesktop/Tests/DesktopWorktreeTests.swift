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

    @Test("A cargo build of the daemon names the worktree that holds rust/target")
    func cargo() {
        #expect(DesktopWorktree.cargoWorktree(
            ofExecutable: "/Users/me/worktrees/screen-reader/rust/target/debug/traild"
        ) == "screen-reader")
        #expect(DesktopWorktree.cargoWorktree(ofExecutable: "/opt/trail/target/debug/traild") == nil)
        #expect(DesktopWorktree.cargoWorktree(ofExecutable: "/w/a/target/debug/traild") == nil)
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
