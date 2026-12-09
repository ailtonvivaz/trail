import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

/// Lines captured from a real `xcodebuild -downloadPlatform iOS -buildVersion 24C5049d` on a
/// pt-BR Mac, plus the en-locale form of the same lines.
@Suite("Xcode download output parser")
struct XcodeDownloadOutputParserTests {
    private let parser = XcodeDownloadOutputParser(expectedTotalBytes: 8_990_000_000)
    private let prefix = "Downloading iOS 27.3 Simulator (24C5049d) (arm64): "

    @Test("A progress line with byte counts, in either locale")
    func bytesLine() {
        let expected = XcodeDownloadLineEvent.progress(PlatformSetupProgress(
            phase: .downloading, bytesDone: 6_350_000_000, bytesTotal: 8_990_000_000
        ))
        #expect(parser.parse(prefix + "70,6% (6,35 GB of 8,99 GB)") == expected)
        #expect(parser.parse(prefix + "70.6% (6.35 GB of 8.99 GB)") == expected)
        #expect(parser.parse(prefix + "0,0% (66 kB of 8,99 GB)") == .progress(PlatformSetupProgress(
            phase: .downloading, bytesDone: 66_000, bytesTotal: 8_990_000_000
        )))
    }

    @Test("A bare percentage scales the expected total")
    func percentOnly() {
        #expect(parser.parse(prefix + "50,0%") == .progress(PlatformSetupProgress(
            phase: .downloading, bytesDone: 4_495_000_000, bytesTotal: 8_990_000_000
        )))
    }

    @Test("Finding, preparing, installing, done and the installed line")
    func phases() {
        let preparing = XcodeDownloadLineEvent.progress(PlatformSetupProgress(phase: .preparing))
        #expect(parser.parse("Finding content...") == preparing)
        #expect(parser.parse(prefix) == preparing)
        #expect(parser.parse(prefix + "Preparing to download...") == preparing)
        #expect(parser.parse(prefix + "Installing...             ") == .progress(PlatformSetupProgress(phase: .installing)))
        #expect(parser.parse(prefix + "Done.        ") == .finished)
        #expect(parser.parse("iOS 27.3 (24C5049d) - 03AD849E-1418-4E11-A481-6B30D5E90CF5") == .finished)
    }

    @Test("Duplicate means already installed")
    func duplicate() {
        #expect(parser.parse("Error: Duplicate of iOS 27.2 Simulator Runtime") == .alreadyInstalled)
    }

    @Test("Unknown and empty lines are ignored")
    func unknown() {
        #expect(parser.parse("") == nil)
        #expect(parser.parse("   ") == nil)
        #expect(parser.parse("xcodebuild: note: something else") == nil)
        #expect(parser.parse("(((") == nil)
    }
}

@Suite("Xcode download failure classifier")
struct XcodeDownloadFailureClassifierTests {
    @Test(
        "Known failures map to their class",
        arguments: [
            (Int32(70), "NSURLErrorDomain Code=-1001 The request timed out.", PlatformSetupFailureClass.timeout),
            (Int32(70), "Error Domain=DVTDownloadableErrorDomain Code=41 \"Unable to download\"", .server),
            (Int32(70), "Error Domain=DVTDownloadableErrorDomain Code=49 \"x\"", .server),
            (Int32(1), "server returned HTTP 503", .server),
            (Int32(1), "The Internet connection appears to be offline. (-1009)", .network),
            (Int32(1), "The network connection was lost.", .network),
            (Int32(1), "NSURLErrorDomain Code=-1005", .network),
            (Int32(1), "No space left on device", .disk),
            (Int32(1), "There is not enough space to install", .disk),
            (Int32(127), "", .tool),
            (Int32(70), "something weird", .unknown),
        ]
    )
    func classes(exit: Int32, stderr: String, expected: PlatformSetupFailureClass) {
        #expect(XcodeDownloadFailureClassifier.classify(exitCode: exit, stderrTail: stderr) == expected)
    }

    @Test("A missing tool wins")
    func toolMissing() {
        #expect(XcodeDownloadFailureClassifier.classify(exitCode: nil, stderrTail: "", toolMissing: true) == .tool)
    }
}
