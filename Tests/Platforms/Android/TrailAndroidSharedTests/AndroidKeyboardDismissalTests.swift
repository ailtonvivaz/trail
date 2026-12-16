import Foundation
import Testing

@testable import TrailAndroidShared

/// The question asked in the guest right before Back, run by this Mac's shell over a pretend guest.
@Suite("Android keyboard state before Back", .timeLimit(.minutes(1)))
struct AndroidKeyboardDismissalTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let testDescription: String
        /// Where the keyboard is at each look, nil when the guest says it is not shown. The last repeats.
        let looks: [Int?]
        let isShown: Bool
    }

    @Test("Back is let through only for a keyboard that is shown and at rest", arguments: [
        Case(testDescription: "not shown", looks: [nil], isShown: false),
        Case(testDescription: "shown and at rest", looks: [1_500], isShown: true),
        Case(testDescription: "leaving: still shown on the first look", looks: [1_600, nil], isShown: false),
        Case(testDescription: "leaving slowly", looks: [1_600, 2_000, nil], isShown: false),
        Case(testDescription: "arriving", looks: [2_000, 1_500], isShown: true),
        Case(testDescription: "never at rest", looks: [1, 2, 3, 4, 5, 6], isShown: false),
    ])
    func state(_ example: Case) throws {
        #expect(AndroidKeyboardDismissal.isShown(shellOutput: try Self.run(example.looks)) == example.isShown)
    }

    /// `sleep` only moves the pretend guest to its next look.
    private static func run(_ looks: [Int?]) throws -> String {
        let answers = looks.enumerated().map { index, top in
            let pattern = index == looks.count - 1 ? "*" : "\(index)"
            let shown = "echo '  mShowRequested=\(top != nil) mInputShown=\(top != nil)'"
            let place = top.map { "echo '  touchableRegion=SkRegion((0,\($0),1080,2400)),'" } ?? ":"
            return "\(pattern)) if [ \"$1\" = input_method ]; then \(shown); else \(place); fi ;;"
        }
        let guest = """
        step=0
        sleep() { step=$((step + 1)); }
        dumpsys() { case $step in
        \(answers.joined(separator: "\n"))
        esac; }

        """
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", guest + AndroidKeyboardDismissal.shellScript]
        process.standardOutput = output
        try process.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
