import Foundation
import Testing
@testable import TrailIOSSimulatorTools

@Suite("Trail Microphone driver")
struct TrailMicrophoneDriverTests {
    @Test("The manifest matches what the administrator step computes with shasum and sort")
    func manifestMatchesShell() throws {
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-microphone-\(UUID().uuidString)/TrailMicrophone.driver", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent()) }
        for (path, contents) in [
            "Contents/Info.plist": "plist",
            "Contents/MacOS/TrailMicrophone": "binary",
            "Contents/Resources/TrailSourceVersion": "abc",
            "Contents/_CodeSignature/CodeResources": "signature",
        ] {
            let file = bundle.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: file)
        }

        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "cd \"$1\" && /usr/bin/find . -type f -exec /usr/bin/shasum -a 256 {} + | LC_ALL=C /usr/bin/sort -k2", "sh", bundle.path]
        let output = Pipe()
        shell.standardOutput = output
        try shell.run()
        shell.waitUntilExit()
        let expected = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .newlines)

        #expect(try TrailMicrophoneDriver.manifest(of: bundle) == expected)
    }

    @Test("A link inside the bundle is refused")
    func refusesLinks() throws {
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-microphone-\(UUID().uuidString)/TrailMicrophone.driver", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: bundle.appendingPathComponent("link"), withDestinationURL: URL(fileURLWithPath: "/etc/hosts")
        )
        #expect(throws: (any Error).self) { try TrailMicrophoneDriver.manifest(of: bundle) }
    }

    @Test("Shell and AppleScript quoting keep paths and text literal")
    func quoting() {
        #expect(TrailMicrophoneDriver.quoted("/a b/it's") == "'/a b/it'\\''s'")
        #expect(TrailMicrophoneDriver.appleScriptString(#"say "hi" \ ok"#) == #""say \"hi\" \\ ok""#)
    }
}
