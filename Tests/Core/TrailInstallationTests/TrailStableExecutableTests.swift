import Foundation
import Testing

@testable import TrailInstallation

/// The path an agent starts, with every file in a temporary folder.
@Suite("TrailStableExecutable")
struct TrailStableExecutableTests {
    private struct Sandbox {
        let root: URL
        let physical: URL
        let linkDirectory: URL
        let managedLink: URL
        let home: URL

        init(physicalPath: String = "libexec/\(TrailProduct.formulaName)/\(TrailProduct.commandName)") throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("trail-stable-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            physical = root.appendingPathComponent(physicalPath)
            linkDirectory = root.appendingPathComponent("managed", isDirectory: true)
            managedLink = linkDirectory.appendingPathComponent(TrailProduct.commandName)
            home = root.appendingPathComponent("home", isDirectory: true)
            for directory in [physical.deletingLastPathComponent(), home] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try Data("#!/bin/sh\n".utf8).write(to: physical)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: physical.path)
        }

        func link(at url: URL, to target: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        }

        var commandLink: TrailCommandLink {
            TrailCommandLink(
                home: home,
                environment: [TrailCommandLink.directoryEnvironmentKey: linkDirectory.path],
                development: true,
                executable: physical
            )
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test("the managed link wins when it points here")
    func managedLinkFirst() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        try sandbox.link(at: sandbox.managedLink, to: sandbox.physical)
        let homebrew = sandbox.root.appendingPathComponent("brew/bin/\(TrailProduct.commandName)")
        try sandbox.link(at: homebrew, to: sandbox.physical)

        let stable = TrailStableExecutable.resolve(
            link: sandbox.commandLink, invoked: homebrew, current: sandbox.physical
        )
        #expect(stable == .init(path: sandbox.managedLink.path, warning: nil))
    }

    @Test("without a managed link, the invoked path wins when it is a link that resolves here")
    func invokedLinkSecond() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let homebrew = sandbox.root.appendingPathComponent("brew/bin/\(TrailProduct.commandName)")
        try sandbox.link(at: homebrew, to: sandbox.physical)

        let stable = TrailStableExecutable.resolve(
            link: sandbox.commandLink, invoked: homebrew, current: sandbox.physical
        )
        #expect(stable == .init(path: homebrew.path, warning: nil))
    }

    @Test("a managed link to another Trail is not used")
    func managedLinkToAnotherTrailIsSkipped() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let another = sandbox.root.appendingPathComponent("another/\(TrailProduct.commandName)")
        try FileManager.default.createDirectory(at: another.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: another)
        try sandbox.link(at: sandbox.managedLink, to: another)

        let stable = TrailStableExecutable.resolve(
            link: sandbox.commandLink, invoked: sandbox.physical, current: sandbox.physical
        )
        #expect(stable == .init(path: sandbox.physical.path, warning: nil))
    }

    @Test("the physical path is the last resort, and it warns inside a Homebrew Cellar")
    func physicalLast() throws {
        let plain = try Sandbox()
        defer { plain.remove() }
        let notALink = TrailStableExecutable.resolve(
            link: plain.commandLink, invoked: plain.physical, current: plain.physical
        )
        #expect(notALink == .init(path: plain.physical.path, warning: nil))

        let cellar = try Sandbox(
            physicalPath: "Cellar/\(TrailProduct.formulaName)/1.2.0/libexec/\(TrailProduct.commandName)"
        )
        defer { cellar.remove() }
        let stable = TrailStableExecutable.resolve(
            link: cellar.commandLink, invoked: cellar.physical, current: cellar.physical
        )
        #expect(stable.path == cellar.physical.path)
        // The guidance names the path Homebrew keeps across upgrades, never a Trail-managed link.
        let kept = cellar.root.appendingPathComponent("bin/\(TrailProduct.commandName)").path
        #expect(stable.warning?.contains("Use \(kept)") == true)
        #expect(stable.warning?.contains("cli install") == false)

        // Once Homebrew's link resolves here, that path is the answer and nothing warns.
        try cellar.link(at: URL(fileURLWithPath: kept), to: cellar.physical)
        let linked = TrailStableExecutable.resolve(
            link: cellar.commandLink, invoked: cellar.physical, current: cellar.physical
        )
        #expect(linked == .init(path: kept, warning: nil))
    }

    @Test("ensureCommandLink installs the missing link and answers its path")
    func ensureInstallsMissingLink() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        #expect(sandbox.commandLink.state() == .absent)

        let stable = TrailStableExecutable.ensureCommandLink(
            link: sandbox.commandLink, invoked: sandbox.physical, current: sandbox.physical
        )
        #expect(stable == .init(path: sandbox.managedLink.path, warning: nil))
        #expect(sandbox.commandLink.state() == .pointsHere)
    }

    @Test("connecting a client never shadows a command already on PATH")
    func preservesPathChoice() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let existing = sandbox.root.appendingPathComponent("other/bin/trail")
        try FileManager.default.createDirectory(at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: existing)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: existing.path)
        let link = TrailCommandLink(
            home: sandbox.home,
            environment: [
                TrailCommandLink.directoryEnvironmentKey: sandbox.linkDirectory.path,
                "PATH": "\(sandbox.linkDirectory.path):\(existing.deletingLastPathComponent().path)",
            ],
            development: true, executable: sandbox.physical
        )
        let stable = TrailStableExecutable.ensureCommandLink(link: link, invoked: sandbox.physical, current: sandbox.physical)
        #expect(link.state() == .absent)
        #expect(link.firstOnPath == existing)
        #expect(stable.path == sandbox.physical.path)
    }

    @Test("a cask linking into Applications needs no extra command link even with an empty GUI PATH")
    func respectsCaskLink() throws {
        let sandbox = try Sandbox(physicalPath: "Applications/Trail.app/Contents/MacOS/trail")
        defer { sandbox.remove() }
        let prefix = sandbox.root.appendingPathComponent("brew")
        let cask = prefix.appendingPathComponent("bin/trail")
        try sandbox.link(at: cask, to: sandbox.physical)
        let link = TrailCommandLink(
            home: sandbox.home,
            environment: [TrailCommandLink.directoryEnvironmentKey: sandbox.linkDirectory.path, "HOMEBREW_PREFIX": prefix.path],
            development: true, executable: sandbox.physical
        )
        let stable = TrailStableExecutable.ensureCommandLink(link: link, invoked: sandbox.physical, current: sandbox.physical)
        #expect(link.state() == .absent)
        #expect(stable.path == sandbox.physical.path)
        #expect(TrailStableExecutable.resolve(link: link, invoked: cask, current: sandbox.physical).path == cask.path)
        #expect(TrailCommandLinkReport(link: link).pathHint == nil)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: cask.path) == sandbox.physical.path)
    }

    @Test("ensureCommandLink leaves a link to another live Trail alone and answers the physical path")
    func ensureKeepsAnotherTrailsLink() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let another = sandbox.root.appendingPathComponent("another/\(TrailProduct.commandName)")
        try FileManager.default.createDirectory(at: another.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: another)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: another.path)
        try Data("#!/bin/sh\n".utf8).write(
            to: another.deletingLastPathComponent().appendingPathComponent(TrailProduct.daemonName))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: another.deletingLastPathComponent().appendingPathComponent(TrailProduct.daemonName).path)
        try sandbox.link(at: sandbox.managedLink, to: another)

        let stable = TrailStableExecutable.ensureCommandLink(
            link: sandbox.commandLink, invoked: sandbox.physical, current: sandbox.physical
        )
        #expect(stable.path == sandbox.physical.path)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: sandbox.managedLink.path) == another.path)
    }

    @Test("ensureCommandLink without a link location (development build) falls back to the physical path")
    func ensureWithoutLocation() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let link = TrailCommandLink(home: sandbox.home, environment: [:], development: true, executable: sandbox.physical)
        #expect(link.location == nil)

        let stable = TrailStableExecutable.ensureCommandLink(
            link: link, invoked: sandbox.physical, current: sandbox.physical
        )
        #expect(stable == .init(path: sandbox.physical.path, warning: nil))
    }
}
