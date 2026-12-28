import Foundation
import Testing
@testable import TrailInstallation

struct TrailCommandLinkTests {
    /// A temporary home with a "this" installation and helpers to build the other states.
    private struct Sandbox {
        let root: URL
        let linkDirectory: URL
        let appExecutable: URL
        let environment: [String: String]

        init(path: String? = nil) throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("trail-link-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            linkDirectory = root.appendingPathComponent("bin", isDirectory: true)
            appExecutable = root.appendingPathComponent("Trail.app/Contents/MacOS/\(TrailProduct.commandName)")
            try FileManager.default.createDirectory(at: linkDirectory, withIntermediateDirectories: true)
            try Self.makeExecutable(appExecutable)
            environment = [
                TrailCommandLink.directoryEnvironmentKey: linkDirectory.path,
                "PATH": path ?? "\(linkDirectory.path):/usr/bin",
            ]
        }

        static func makeExecutable(_ url: URL) throws {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data("#!/bin/sh\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        func link(executable: URL? = nil, development: Bool = false, path: String? = nil) -> TrailCommandLink {
            var environment = environment
            if let path { environment["PATH"] = path }
            return TrailCommandLink(
                home: root, environment: environment, development: development,
                executable: executable ?? appExecutable
            )
        }

        var location: URL { linkDirectory.appendingPathComponent(TrailProduct.commandName) }

        func cleanUp() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func anotherProgramNamedLikeTheCommandIsNotTrails() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        let tool = box.root.appendingPathComponent("legacy/bin/\(TrailProduct.commandName)")
        try Sandbox.makeExecutable(tool)
        try FileManager.default.createSymbolicLink(atPath: box.location.path, withDestinationPath: tool.path)
        guard case .notTrails = box.link().state() else {
            Issue.record("A live program without Trail's traild beside it is not Trail's"); return
        }
        #expect(throws: TrailCommandLink.Error.self) { try box.link().install(replacingAnotherTrail: true) }

        // Gone: still not Trail's, so the start-up repair leaves it alone.
        try FileManager.default.removeItem(at: tool)
        guard case .notTrails = box.link().state() else {
            Issue.record("A broken link outside a Trail install is not Trail's"); return
        }
        #expect(!box.link().repairIfBroken())
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: box.location.path) == tool.path)

        // With Trail's daemon beside it, a standalone install counts as another Trail.
        try Sandbox.makeExecutable(tool)
        try Sandbox.makeExecutable(tool.deletingLastPathComponent().appendingPathComponent(TrailProduct.daemonName))
        #expect(box.link().state() == .pointsToAnotherTrail(target: tool.path, exists: true))
    }

    @Test func brokenLinkIntoAnotherAppIsRefusedAndLeftIntact() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        let foreign = box.root.appendingPathComponent("Example.app/Contents/MacOS/\(TrailProduct.commandName)")
        try FileManager.default.createSymbolicLink(at: box.location, withDestinationURL: foreign)

        guard case .notTrails = box.link().state() else {
            Issue.record("A broken link into another app is not Trail's"); return
        }
        #expect(!box.link().repairIfBroken())
        #expect(throws: TrailCommandLink.Error.self) { try box.link().install() }
        #expect(throws: TrailCommandLink.Error.self) { try box.link().install(replacingAnotherTrail: true) }
        #expect(throws: TrailCommandLink.Error.self) { try box.link().remove() }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: box.location.path) == foreign.path)
    }

    @Test func brokenLinkRepairNeverShadowsTheWorkingCommand() throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        let missing = box.root.appendingPathComponent("Trail Old.app/Contents/MacOS/trail")
        let working = box.root.appendingPathComponent("brew/bin/trail")
        try FileManager.default.createSymbolicLink(at: box.location, withDestinationURL: missing)
        try Sandbox.makeExecutable(working)
        let link = box.link(path: "\(box.linkDirectory.path):\(working.deletingLastPathComponent().path)")
        #expect(link.firstOnPath == working)
        #expect(!link.repairIfBroken())
        #expect(link.linkTarget?.path == missing.path)
    }

    @Test func brokenLinkIntoARenamedTrailAppIsRepaired() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        let moved = box.root.appendingPathComponent("Trail 2.app/Contents/MacOS/\(TrailProduct.commandName)")
        try FileManager.default.createSymbolicLink(at: box.location, withDestinationURL: moved)
        #expect(box.link().repairIfBroken())
        #expect(box.link().state() == .pointsHere)
    }

    @Test func brokenLinkIntoAHomebrewInstallIsRepaired() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        let cellar = box.root.appendingPathComponent(
            "Cellar/\(TrailProduct.formulaName)/1.0.0/libexec/\(TrailProduct.commandName)")
        try FileManager.default.createSymbolicLink(at: box.location, withDestinationURL: cellar)
        #expect(box.link().state() == .pointsToAnotherTrail(target: cellar.path, exists: false))
        #expect(box.link().repairIfBroken())
        #expect(box.link().state() == .pointsHere)
    }

    @Test func mountedDiskImageIsRefused() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        let mounted = URL(fileURLWithPath: "/Volumes/Trail/Trail.app/Contents/MacOS/\(TrailProduct.commandName)")
        #expect(TrailCommandLink.isTranslocated(mounted))
        #expect(throws: TrailCommandLink.Error.self) { try box.link(executable: mounted).install() }
    }

    @Test func absent() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        #expect(box.link().state() == .absent)
    }

    @Test func installThenPointsHereAndIsIdempotent() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        #expect(try box.link().install() == .pointsHere)
        #expect(try box.link().install() == .pointsHere)
        let destination = try FileManager.default.destinationOfSymbolicLink(atPath: box.location.path)
        #expect(destination == box.appExecutable.path)
    }

    @Test func anotherTrailAliveNeedsReplace() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        let other = box.root.appendingPathComponent("Other/Trail.app/Contents/MacOS/\(TrailProduct.commandName)")
        try Sandbox.makeExecutable(other)
        try FileManager.default.createSymbolicLink(at: box.location, withDestinationURL: other)

        #expect(box.link().state() == .pointsToAnotherTrail(target: other.path, exists: true))
        #expect(throws: TrailCommandLink.Error.anotherTrail(target: other.path)) { try box.link().install() }
        #expect(throws: TrailCommandLink.Error.anotherTrail(target: other.path)) { try box.link().remove() }
        #expect(try box.link().install(replacingAnotherTrail: true) == .pointsHere)
    }

    @Test func anotherTrailRemovedIsRepairedAndRemovable() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        let gone = box.root.appendingPathComponent("Gone/Trail.app/Contents/MacOS/\(TrailProduct.commandName)")
        try FileManager.default.createSymbolicLink(at: box.location, withDestinationURL: gone)
        #expect(box.link().state() == .pointsToAnotherTrail(target: gone.path, exists: false))

        #expect(box.link().repairIfBroken())
        #expect(box.link().state() == .pointsHere)

        try FileManager.default.removeItem(at: box.location)
        try FileManager.default.createSymbolicLink(at: box.location, withDestinationURL: gone)
        #expect(try box.link().remove() == .absent)
    }

    @Test func repairNeverCreatesAbsentNorTouchesOthers() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        #expect(!box.link().repairIfBroken())
        #expect(box.link().state() == .absent)

        let other = box.root.appendingPathComponent("Other/Trail.app/Contents/MacOS/\(TrailProduct.commandName)")
        try Sandbox.makeExecutable(other)
        try FileManager.default.createSymbolicLink(at: box.location, withDestinationURL: other)
        #expect(!box.link().repairIfBroken())
        #expect(box.link().state() == .pointsToAnotherTrail(target: other.path, exists: true))
    }

    @Test func repairOncePerProcessRunsOnlyOnce() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        let gone = box.root.appendingPathComponent("Gone/Trail.app/Contents/MacOS/\(TrailProduct.commandName)")
        try FileManager.default.createSymbolicLink(at: box.location, withDestinationURL: gone)
        TrailCommandLink.repairOncePerProcess(link: box.link())
        // Whatever ran first in this process, a second attempt on a re-broken link changes nothing.
        try FileManager.default.removeItem(at: box.location)
        try FileManager.default.createSymbolicLink(at: box.location, withDestinationURL: gone)
        TrailCommandLink.repairOncePerProcess(link: box.link())
        #expect(box.link().state() == .pointsToAnotherTrail(target: gone.path, exists: false))
    }

    @Test func regularFileIsNeverTouched() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        try Data("mine".utf8).write(to: box.location)
        #expect(box.link().state() == .notTrails("a regular file"))
        #expect(throws: TrailCommandLink.Error.notTrails("a regular file")) {
            try box.link().install(replacingAnotherTrail: true)
        }
        #expect(throws: TrailCommandLink.Error.notTrails("a regular file")) { try box.link().remove() }
        #expect(try String(contentsOf: box.location, encoding: .utf8) == "mine")
    }

    @Test func linkToAnotherProgramIsNeverTouched() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        let program = box.root.appendingPathComponent("usr/bin/node")
        try Sandbox.makeExecutable(program)
        try FileManager.default.createSymbolicLink(at: box.location, withDestinationURL: program)
        let expected = TrailCommandLink.State.notTrails("a link to \(program.path)")
        #expect(box.link().state() == expected)
        #expect(throws: TrailCommandLink.Error.notTrails("a link to \(program.path)")) {
            try box.link().install(replacingAnotherTrail: true)
        }
        #expect(throws: TrailCommandLink.Error.notTrails("a link to \(program.path)")) { try box.link().remove() }
        #expect(!box.link().repairIfBroken())
    }

    @Test func pathWithAndWithoutTheFolder() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        #expect(box.link().directoryIsOnPath)
        #expect(!box.link(path: "/usr/bin:/bin").directoryIsOnPath)
        #expect(!box.link(path: "").directoryIsOnPath)

        try box.link().install()
        #expect(box.link().firstOnPath?.path == box.location.path)
        #expect(box.link(path: "/nonexistent").firstOnPath == nil)
    }

    @Test func translocatedAppIsRefused() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        let translocated = box.root
            .appendingPathComponent("AppTranslocation/ABC/d/Trail.app/Contents/MacOS/\(TrailProduct.commandName)")
        try Sandbox.makeExecutable(translocated)
        #expect(throws: TrailCommandLink.Error.translocated) {
            try box.link(executable: translocated).install()
        }
        #expect(box.link().state() == .absent)
    }

    @Test func developmentBuildNeedsTheFolderOverride() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        let bare = TrailCommandLink(home: box.root, environment: [:], development: true, executable: box.appExecutable)
        #expect(bare.location == nil)
        #expect(throws: TrailCommandLink.Error.developmentBuild) { try bare.install() }
        #expect(throws: TrailCommandLink.Error.developmentBuild) { try bare.remove() }
        #expect(!bare.repairIfBroken())
        #expect(!FileManager.default.fileExists(atPath: box.root.appendingPathComponent(".local").path))

        #expect(try box.link(development: true).install() == .pointsHere)
    }

    @Test func releaseDefaultsToDotLocalBinInHome() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        let release = TrailCommandLink(home: box.root, environment: [:], development: false, executable: box.appExecutable)
        #expect(release.location == box.root.appendingPathComponent(".local/bin/\(TrailProduct.commandName)"))
        #expect(try release.install() == .pointsHere)
        #expect(try release.remove() == .absent)
    }

    @Test func replaceIsAtomicAndLeavesNoTemporaryLink() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        let other = box.root.appendingPathComponent("Other/Trail.app/Contents/MacOS/\(TrailProduct.commandName)")
        try Sandbox.makeExecutable(other)
        try FileManager.default.createSymbolicLink(at: box.location, withDestinationURL: other)
        try box.link().install(replacingAnotherTrail: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: box.linkDirectory.path)
        #expect(names == [TrailProduct.commandName])
    }

    @Test func removeOfLinkPointingHere() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        try box.link().install()
        #expect(try box.link().remove() == .absent)
        #expect(try box.link().remove() == .absent)
    }

    @Test func targetVersionComesFromTheBundle() throws {
        let box = try Sandbox(); defer { box.cleanUp() }
        let plist: [String: Any] = ["CFBundleShortVersionString": "1.2.3"]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: box.root.appendingPathComponent("Trail.app/Contents/Info.plist"))
        #expect(TrailCommandLink.version(ofTarget: box.appExecutable) == "1.2.3")
        #expect(TrailCommandLink.version(ofTarget: box.root.appendingPathComponent("elsewhere")) == nil)
    }

    @Test func linkTargetIsTheInstallationCommandNotTheProcessBinary() {
        let macOS = URL(fileURLWithPath: "/Applications/Trail.app/Contents/MacOS", isDirectory: true)
        let command = macOS.appendingPathComponent(TrailProduct.commandName).path
        let fromApp = TrailCommandExecutable.resolve(
            clientExecutable: macOS.appendingPathComponent("TrailDesktop"),
            fileExists: { $0 == command }
        )
        #expect(fromApp?.path == command)
        let withoutCommand = TrailCommandExecutable.resolve(
            clientExecutable: macOS.appendingPathComponent("TrailDesktop"),
            fileExists: { _ in false }
        )
        #expect(withoutCommand == nil)
    }

    @Test func pathHintNamesTheLinkFolder() {
        let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
        let inHome = TrailCommandLink(home: home, environment: ["PATH": "/usr/bin"], development: false, executable: nil)
        #expect(inHome.pathHint == #"export PATH="$HOME/.local/bin:$PATH""#)
        let elsewhere = TrailCommandLink(
            home: home,
            environment: ["PATH": "/usr/bin", TrailCommandLink.directoryEnvironmentKey: "/tmp/links"],
            development: true,
            executable: nil
        )
        #expect(elsewhere.pathHint == #"export PATH="/tmp/links:$PATH""#)
        let debugWithoutOverride = TrailCommandLink(home: home, environment: [:], development: true, executable: nil)
        #expect(debugWithoutOverride.pathHint == nil)
    }
}
