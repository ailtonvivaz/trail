import ArgumentParser
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Synchronization
import Testing
import TrailClient
import TrailInstallation
@testable import TrailCommandLine

@Suite("Trail CLI output commands")
struct TrailOutputCommandTests {
    @Test("Two tasks in one directory keep their defaults across fresh invocations")
    func sessionDefaults() async throws {
        let backend = OutputCommandBackend()
        for (task, arguments) in [("first", ["screen"]), ("second", ["screen"]),
                                  ("first", ["screen", "--device", "B"]), ("first", ["screen"])] {
            try await TrailCommand.execute(
                arguments: arguments,
                environment: backend.environment(
                    variables: task == "second" ? ["TRAIL_DEVICE": "B"] : [:],
                    clientInstanceID: task, output: OutputCapture()
                )
            )
        }
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(
                arguments: ["screen"],
                environment: backend.environment(variables: ["TRAIL_SESSION_ID": "two tasks"], output: OutputCapture())
            )
        }
        #expect(backend.calls == [
            "screenInfo:@session:first:@started", "screenInfo:@session:second:B",
            "screenInfo:B", "screenInfo:@session:first:@started",
        ])
    }

    @Test("screen uses shared device precedence and emits the stable JSON envelope")
    func screenJSON() async throws {
        let output = OutputCapture()
        let backend = OutputCommandBackend()

        try await TrailCommand.execute(
            arguments: ["screen", "--device", "ios:explicit", "--json"],
            environment: backend.environment(
                variables: ["TRAIL_DEVICE": "ios:environment"],
                output: output
            )
        )

        #expect(backend.calls == ["screenInfo:ios:explicit"])
        let envelope = try decodeOutputObject(output.standardOutput)
        #expect(envelope["command"] as? String == "screen")
        #expect(envelope["status"] as? String == "success")
        // Brief by default: the ScreenInfoBrief MCP serializes, not the whole geometry.
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(Set(data.keys) == ["viewport", "scale", "orientation"])
        #expect(data["orientation"] as? String == "portrait")
        #expect(data["geometry"] == nil)
        #expect(output.standardError.isEmpty)
    }

    @Test("screen info text is three lines")
    func screenInfoText() async throws {
        let brief = OutputCapture()
        try await TrailCommand.execute(
            arguments: ["screen", "info", "--device", "ios:explicit"],
            environment: OutputCommandBackend().environment(output: brief)
        )
        let lines = brief.standardOutput.split(separator: "\n").map(String.init)
        #expect(lines.count == 3, "\(brief.standardOutput)")
        #expect(lines[0].hasPrefix("Viewport: ") && lines[0].hasSuffix(" pt"))
        #expect(lines[1].hasPrefix("Scale: "))
        #expect(lines[2] == "Orientation: portrait")
    }

    @Test("a daemon coexistence notice warns once on stderr and rides the JSON envelope")
    func daemonNoticeWarnsOnceAndRidesEnvelope() async throws {
        let output = OutputCapture()
        let backend = OutputCommandBackend()
        let pending = Mutex<DaemonCoexistence.Notice?>(.newerDaemon)
        let environment = backend.environment(
            output: output,
            takeDaemonNotice: { pending.withLock { notice in defer { notice = nil }; return notice } }
        )

        try await TrailCommand.execute(arguments: ["screen", "--device", "ios:a", "--json"], environment: environment)

        let envelope = try decodeOutputObject(output.standardOutput)
        #expect(envelope["notice"] as? String == "newer_daemon")
        #expect(output.standardError.hasPrefix("warning [newer_daemon]: A newer Trail daemon is running"))
        #expect(output.standardError.split(separator: "\n").count == 1)

        // The notice is handed out once: the next result in the process carries none.
        try await TrailCommand.execute(arguments: ["screen", "--device", "ios:a", "--json"], environment: environment)
        let second = try decodeOutputObject(output.standardOutput.split(separator: "\n").last.map(String.init) ?? "")
        #expect(second["notice"] == nil)
        #expect(output.standardError.split(separator: "\n").count == 1)
    }

    @Test("a failed command still carries the daemon notice in the JSON failure envelope")
    func daemonNoticeRidesFailureEnvelope() async throws {
        let output = OutputCapture()
        let backend = OutputCommandBackend()
        let environment = backend.environment(output: output, takeDaemonNotice: { .newerDaemon })

        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(arguments: ["daemon", "stop", "--json"], environment: environment)
        }

        let envelope = try decodeOutputObject(output.standardOutput)
        #expect(envelope["status"] as? String == "error")
        #expect(envelope["notice"] as? String == "newer_daemon")
        #expect(output.standardError.contains("warning [newer_daemon]"))
    }

    @Test("a notice also warns in human output and leaves stdout alone")
    func daemonNoticeInHumanOutput() async throws {
        let output = OutputCapture()
        let backend = OutputCommandBackend()
        let environment = backend.environment(
            output: output,
            takeDaemonNotice: { .sameVersionOtherBuild }
        )

        try await TrailCommand.execute(arguments: ["screen", "--device", "ios:a"], environment: environment)

        #expect(output.standardError.hasPrefix("warning [same_version_other_build]:"))
        #expect(!output.standardOutput.contains("warning"))
    }

    @Test("screen protected reads the protected screen as JSON and as one human line")
    func screenProtected() async throws {
        let output = OutputCapture()
        let backend = OutputCommandBackend()
        try await TrailCommand.execute(
            arguments: ["screen", "protected", "--device", "android:explicit", "--json"],
            environment: backend.environment(output: output)
        )
        #expect(backend.calls == ["protectedScreen:android:explicit"])
        let envelope = try decodeOutputObject(output.standardOutput)
        #expect(envelope["command"] as? String == "screen.protected")
        let data = try #require(envelope["data"] as? [String: Any])
        let screen = try #require(data["protectedScreen"] as? [String: Any])
        #expect(screen["kind"] as? String == "lockScreen")
        #expect(screen["credential"] as? String == "pin")

        let human = OutputCapture()
        try await TrailCommand.execute(
            arguments: ["screen", "protected", "--device", "android:explicit"],
            environment: OutputCommandBackend().environment(output: human)
        )
        #expect(human.standardOutput.contains("Protected: Lock screen PIN entry."))
    }

    @Test("The human line says when nothing is protected and names the app otherwise")
    func protectedScreenLines() {
        #expect(protectedScreenDescription(nil).hasPrefix("Not protected"))
        #expect(protectedScreenDescription(ProtectedScreen(kind: .application, packageName: "com.bank"))
            .contains("Secure screen of com.bank"))
        #expect(protectedScreenDescription(ProtectedScreen(kind: .biometricPrompt, packageName: "com.app"))
            .contains("Fingerprint prompt for com.app"))
        let shown = protectedScreenDescription(ProtectedScreen(kind: .lockScreen, credential: .pin), captureShows: true)
        #expect(shown.contains("Lock screen PIN entry"))
        #expect(shown.contains("show it anyway"))
        #expect(!shown.contains("black"))
    }

    @Test("screenshot keeps PNG out of JSON and passes absolute path plus force to persistence")
    func screenshotJSONAndPersistence() async throws {
        let output = OutputCapture()
        let backend = OutputCommandBackend()
        let workingDirectory = URL(fileURLWithPath: "/tmp/trail-cli-output", isDirectory: true)

        try await TrailCommand.execute(
            arguments: [
                "screen", "image", "capture.png", "--device", "ios:explicit", "--force", "--json", "--resolution", "native",
            ],
            environment: backend.environment(
                output: output,
                currentDirectory: workingDirectory
            )
        )

        #expect(backend.calls == ["captureScreenImage:ios:explicit"])
        let write = try #require(backend.write)
        #expect(write.data == outputScreenshot.png)
        #expect(write.destination.path == "/tmp/trail-cli-output/capture.png")
        #expect(write.overwrite)

        let envelope = try decodeOutputObject(output.standardOutput)
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(data["outputPath"] as? String == "/tmp/trail-cli-output/capture.png")
        #expect(data["byteCount"] as? Int == outputScreenshot.png.count)
        #expect(data["sha256"] as? String == outputScreenshot.sha256)
        #expect(data["png"] == nil)
        #expect(!output.standardOutput.contains("private-png-payload"))
    }

    @Test("snapshot text is the compact agent view, one line per element (J7)")
    func snapshotHumanOutput() async throws {
        let output = OutputCapture()
        let backend = OutputCommandBackend()

        try await TrailCommand.execute(
            arguments: [
                "snapshot", "--app", "app.example", "--device", "ios:explicit",
            ],
            environment: backend.environment(output: output)
        )

        #expect(backend.calls == ["captureAgentPerceptionSnapshot:ios:explicit:app.example"])
        #expect(output.standardOutput.contains("app.example"))
        #expect(output.standardOutput.contains("e0 application \"Example\""))
        #expect(output.standardOutput.contains("e1 button \"Continue\" #continue-button"))
        #expect(output.standardError.isEmpty)
    }

    @Test("snapshot --json stays the full canonical snapshot (J7)")
    func snapshotJSONIsCanonical() async throws {
        let output = OutputCapture()
        let backend = OutputCommandBackend()

        try await TrailCommand.execute(
            arguments: [
                "snapshot", "--app", "app.example", "--device", "ios:explicit", "--json",
            ],
            environment: backend.environment(output: output)
        )

        #expect(backend.calls == ["capturePerceptionSnapshot:ios:explicit:app.example"])
        let envelope = try decodeOutputObject(output.standardOutput)
        let data = try #require(envelope["data"] as? [String: Any])
        #expect((data["elements"] as? [Any])?.count == 2)
    }

    @Test("R2 commands expose only their deliberate arguments")
    func commandSurface() async throws {
        let screen = try await TrailCommand.asyncParseAsRoot([
            "screen", "--device", "ios:one", "--json",
        ])
        let parsedScreen = try #require(screen as? ScreenInfoCommand)
        #expect(parsedScreen.device == "ios:one")
        #expect(parsedScreen.json)

        let screenshot = try await TrailCommand.asyncParseAsRoot([
            "screen", "image", "capture.png", "--force", "--json",
        ])
        let parsedScreenshot = try #require(screenshot as? ScreenImageCommand)
        #expect(parsedScreenshot.outputPath == "capture.png")
        #expect(parsedScreenshot.force)
        #expect(parsedScreenshot.json)

        let snapshot = try await TrailCommand.asyncParseAsRoot([
            "snapshot", "--app", "app.example", "--device", "ios:one",
        ])
        let parsedSnapshot = try #require(snapshot as? SnapshotCommand)
        #expect(parsedSnapshot.app == "app.example")
        #expect(parsedSnapshot.device == "ios:one")
    }

    @Test("screenshot reduces by the path extension and never renames; native needs .png")
    func screenshotDefaultResolution() async throws {
        let png = try flatPNG(width: 1206, height: 2622)
        let capture = ScreenCapture(
            deviceID: "ios:explicit", png: png, geometry: outputScreenshot.geometry,
            sha256: outputScreenshot.sha256, sessionID: "session-output", generation: 2,
            capturedAtMonotonicNanoseconds: 51, metadata: outputMetadata
        )

        func run(_ arguments: [String]) async throws -> OutputCommandBackend {
            let backend = OutputCommandBackend(screenshot: capture)
            try await TrailCommand.execute(
                arguments: ["screen", "image"] + arguments + ["--device", "ios:explicit", "--json"],
                environment: backend.environment(output: OutputCapture())
            )
            return backend
        }

        let reducedPNG = try #require(try await run(["capture.png"]).write)
        #expect(reducedPNG.destination.path == "/tmp/capture.png")
        #expect(reducedPNG.data.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        let source = try #require(CGImageSourceCreateWithData(reducedPNG.data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(max(image.width, image.height) == 1024)
        print("REDUCED_PNG bytes=\(reducedPNG.data.count)")

        let jpeg = try #require(try await run(["capture.jpg"]).write)
        #expect(jpeg.destination.path == "/tmp/capture.jpg")
        #expect(jpeg.data.starts(with: [0xFF, 0xD8, 0xFF]))

        let native = try #require(try await run(["capture.png", "--resolution", "native"]).write)
        #expect(native.data == png)

        await #expect(throws: (any Error).self) { _ = try await run(["capture.jpg", "--resolution", "native"]) }
        await #expect(throws: (any Error).self) { _ = try await run(["capture"]) }

        var invalid = try #require(
            try await TrailCommand.asyncParseAsRoot(["screen", "image", "a.png", "--resolution", "x"])
                as? ScreenImageCommand
        )
        await #expect(throws: (any Error).self) { try await invalid.run() }
    }

    @Test("Snapshot accepts an implicit target")
    func implicitTargets() async throws {
        let backend = OutputCommandBackend()
        try await TrailCommand.execute(arguments: ["snapshot"], environment: backend.environment(output: OutputCapture()))
        #expect(backend.calls == ["captureAgentPerceptionSnapshot:@started:focus"])
    }

    @Test("An explicit app and a screen image path require values")
    func requiredArguments() async {
        for arguments in [["screen", "image"], ["snapshot", "--app"]] {
            do {
                _ = try await TrailCommand.asyncParseAsRoot(arguments)
                Issue.record("Unexpectedly parsed incomplete command: \(arguments)")
            } catch {
                // ArgumentParser rejected the incomplete command as required.
            }
        }
    }

    @Test("relative screenshot paths become normalized absolute paths")
    func absolutePath() throws {
        let workingDirectory = URL(fileURLWithPath: "/tmp/trail-cli-working", isDirectory: true)
        let result = try absoluteOutputURL(
            "captures/../screen.png",
            relativeTo: workingDirectory
        )
        #expect(result.path == "/tmp/trail-cli-working/screen.png")
    }

    @Test("Capture show includes the export receipt and missing audio, while list omits the export history")
    func captureReceipts() async throws {
        let exportID = "00000000-0000-4000-8000-000000000001"
        let capture = Capture(
            captureID: "01JBX3M0000000000000000000", kind: .video, name: "Example",
            deviceID: nil, applicationID: nil, phase: .ready, createdAt: Date(timeIntervalSince1970: 100),
            path: "/tmp/example.trailcapture", foldable: false, preview: nil, image: nil,
            video: CaptureVideo(
                endedAt: Date(timeIntervalSince1970: 102), durationMilliseconds: 2_000, timeline: "video/timeline.jsonl",
                segments: [], sound: .recorded(CaptureAudioTrack(
                    file: "video/audio.m4a", startMilliseconds: 0, codec: "aac", sampleRate: 48_000,
                    channels: 2, byteCount: 800, durationMilliseconds: 2_000,
                    gaps: [.init(startMilliseconds: 600, durationMilliseconds: 125)]
                ))
            ),
            exports: [.init(exportID: exportID, phase: .rendering, startedAt: Date(timeIntervalSince1970: 105), progress: 42)]
        )
        let backend = OutputCommandBackend()
        let show = OutputCapture()
        try await TrailCommand.execute(
            arguments: ["capture", "show", capture.captureID],
            environment: backend.environment(output: show, capture: capture)
        )
        #expect(show.standardOutput.contains("Export \(exportID)  rendering  42%"))
        #expect(show.standardOutput.contains("125 ms at 600 ms"))
        let json = OutputCapture()
        try await TrailCommand.execute(
            arguments: ["capture", "show", capture.captureID, "--json"],
            environment: backend.environment(output: json, capture: capture)
        )
        let envelope = try decodeOutputObject(json.standardOutput)
        let data = try #require(envelope["data"] as? [String: Any])
        let exports = try #require(data["exports"] as? [[String: Any]])
        #expect(exports.first?["exportId"] as? String == exportID)
        #expect(exports.first?["progress"] as? Int == 42)
        let list = OutputCapture()
        try await TrailCommand.execute(
            arguments: ["capture", "list", "--json"], environment: backend.environment(output: list, capture: capture)
        )
        #expect(list.standardOutput.contains(capture.captureID))
        #expect(!list.standardOutput.contains(exportID))
    }

    @Test("The exported copy has the local path and the original export ID")
    func exportCopyReceipt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.mp4")
        let destination = directory.appendingPathComponent("copy.mp4")
        try Data("clip".utf8).write(to: source)
        let receipt = CaptureExport(
            captureID: "capture", kind: .video, path: source.path, width: 100, height: 200, byteCount: 4,
            codec: .h264, durationMilliseconds: 300, frames: 9, exportID: UUID().uuidString
        )
        let copy = try await CaptureExportCommand.write(
            reference: .id("capture"), options: .init(), output: destination.path, force: false,
            environment: OutputCommandBackend().environment(output: OutputCapture(), export: receipt), json: true
        )
        #expect(copy.path == destination.path)
        #expect(copy.exportID == receipt.exportID)
        let id = try #require(receipt.exportID)
        #expect(CaptureExportCommand.describe(copy).contains(id))
    }

    @Test("Export keeps the original timing and encoding by default")
    func originalExport() throws {
        let command = try CaptureExportCommand.parse(["capture"])
        #expect(command.options == CaptureExportOptions(framed: true, touches: true, captions: true))
    }

    @Test("Automatic selection leaves the pause list unset", arguments: [
        CaptureExportMode.smart, .accelerated, .highlights,
    ])
    func automaticExport(mode: CaptureExportMode) throws {
        let command = try CaptureExportCommand.parse(["capture", "--mode", mode.rawValue, "--compact"])
        #expect(command.options == CaptureExportOptions(framed: true, touches: true, captions: true, mode: mode, compact: true))
    }

    @Test("Video export sends every interval and failure on the original clock")
    func editedExport() throws {
        let command = try CaptureExportCommand.parse([
            "capture", "--no-framed", "--no-captions", "--mode", "smart", "--compact", "--sensitivity", "strict",
            "--confirmed-pauses", "0-8000", "--confirmed-pauses", "10000-20000",
            "--restored", "4000-6000", "--failures", "18000", "--failures", "20000",
            "--minimum-pause-milliseconds", "2000", "--context-milliseconds", "500",
            "--before-failure-milliseconds", "3000",
        ])
        #expect(command.options == CaptureExportOptions(
            framed: false, touches: true, captions: false, mode: .smart,
            confirmedPauses: [
                .init(startMilliseconds: 0, endMilliseconds: 8000),
                .init(startMilliseconds: 10000, endMilliseconds: 20000),
            ],
            restored: [.init(startMilliseconds: 4000, endMilliseconds: 6000)],
            failures: [18000, 20000], minimumPauseMilliseconds: 2000,
            contextMilliseconds: 500, beforeFailureMilliseconds: 3000, compact: true, sensitivity: .strict
        ))
    }

    @Test("Export intervals require two increasing timestamps", arguments: [
        "", "1", "1-", "-1", "0-0", "2-1", "-1-3", "1-2-3", "0-9223372036854775808",
    ])
    func invalidExportInterval(text: String) {
        #expect(CaptureIntervalArgument(argument: text) == nil)
    }

    @Test("Video export cannot replace source media through a package directory link")
    func protectedPackage() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let package = folder.appendingPathComponent("Example.trailcapture")
        let alias = folder.appendingPathComponent("copy")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: package)
        let destination = alias.appendingPathComponent("source.mp4")
        let original = Data("original".utf8)
        try original.write(to: destination)
        await #expect(throws: TrailClientError(code: .invalidArgument, message: "Choose an output path outside the Capture package.")) {
            try await CaptureExportCommand.write(
                reference: .path(package.path), options: .init(), output: destination.path, force: true,
                environment: OutputCommandBackend().environment(output: OutputCapture()), json: true
            )
        }
        #expect(try Data(contentsOf: destination) == original)
    }

    @Test("Edited and compact exports require a fresh file", arguments: [
        CaptureExportOptions(mode: .smart), .init(mode: .accelerated), .init(mode: .highlights), .init(compact: true),
    ])
    func protectedExport(options: CaptureExportOptions) async throws {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let original = Data("original".utf8)
        try original.write(to: destination)
        defer { try? FileManager.default.removeItem(at: destination) }
        let error = TrailClientError(code: .invalidArgument, message: "Choose a new output path for edited or compact video.")
        await #expect(throws: error) {
            try await CaptureExportCommand.write(
                reference: .id("capture"), options: options, output: destination.path, force: true,
                environment: OutputCommandBackend().environment(output: OutputCapture()), json: true
            )
        }
        #expect(try Data(contentsOf: destination) == original)
    }

    @Test("An occupied output path is refused before requesting a capture export")
    func occupiedExportDestination() async throws {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let original = Data("existing".utf8)
        try original.write(to: destination)
        defer { try? FileManager.default.removeItem(at: destination) }
        // This environment has no export operation. Reaching it would yield an internal error.
        let error = await #expect(throws: TrailClientError.self) {
            try await CaptureExportCommand.write(
                reference: .id("capture"), options: .init(), output: destination.path, force: false,
                environment: OutputCommandBackend().environment(output: OutputCapture()), json: true
            )
        }
        #expect(error?.code == .invalidArgument)
        #expect(try Data(contentsOf: destination) == original)
    }

    @Test("Delivery keeps source measurements and timing, and reports allocation for the copy", arguments: [true, false])
    func copiedExportMap(reportsAllocation: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("export.mp4")
        let destination = folder.appendingPathComponent("copy.mp4")
        let data = Data("export".utf8)
        try data.write(to: source)
        @Sendable func report(_ file: URL, allocated: Int?) -> CaptureExport {
            CaptureExport(
                captureID: "capture", kind: .video, path: file.path, width: 320, height: 640,
                byteCount: data.count, codec: .hevc, durationMilliseconds: 3000, frames: 90, captions: true,
                edits: [.init(
                    sourceStartMilliseconds: 1000, sourceEndMilliseconds: 7000,
                    outputStartMilliseconds: 1000, outputEndMilliseconds: 1000
                )],
                scenarioSteps: [.init(
                    runID: "run-1", index: 0, tool: "tap", outcome: .passed,
                    partial: true, effectUncertain: false,
                    sourceStartMilliseconds: 0, sourceEndMilliseconds: 500,
                    outputStartMilliseconds: 0, outputEndMilliseconds: 500
                )],
                sourceByteCount: 8, allocatedByteCount: allocated, sourceDurationMilliseconds: 9000
            )
        }
        let environment = OutputCommandBackend().environment(
            output: OutputCapture(),
            exportCapture: { _, _ in
                CaptureExportResult(export: report(source, allocated: reportsAllocation ? 1 : nil), metadata: outputMetadata)
            }
        )
        let result = try await CaptureExportCommand.write(
            reference: .id("capture"), options: .init(mode: .smart), output: destination.path,
            force: false, environment: environment, json: true
        )
        let allocation = try destination.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize
        #expect(result == report(destination.standardizedFileURL, allocated: reportsAllocation ? allocation : nil))
        let text = CaptureExportCommand.describe(result)
        let summary = try #require(result.sizeSummary)
        #expect(text.contains(summary + "\nPlayback 9000 ms to 3000 ms (66.7% shorter, 1 edit)."))
        #expect(text.hasSuffix("\n1 Scenario step, 0 failures."))
        #expect(try Data(contentsOf: destination) == data)
    }

    @Test("screenshot writer refuses replacement unless overwrite is explicit")
    func screenshotOverwritePolicy() throws {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-cli-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: destination) }

        let original = Data("original".utf8)
        let replacement = Data("replacement".utf8)
        try TrailScreenshotFile.write(original, to: destination, overwrite: false)
        #expect(try Data(contentsOf: destination) == original)

        #expect(throws: TrailClientError.self) {
            try TrailScreenshotFile.write(replacement, to: destination, overwrite: false)
        }
        #expect(try Data(contentsOf: destination) == original)

        try TrailScreenshotFile.write(replacement, to: destination, overwrite: true)
        #expect(try Data(contentsOf: destination) == replacement)
    }
}

private final class OutputCommandBackend: Sendable {
    struct Write: Sendable {
        let data: Data
        let destination: URL
        let overwrite: Bool
    }

    private struct State: Sendable {
        var calls: [String] = []
        var write: Write?
    }

    private let state = Mutex(State())
    private let screenshot: ScreenCapture

    init(screenshot: ScreenCapture = outputScreenshot) {
        self.screenshot = screenshot
    }

    var calls: [String] { state.withLock { $0.calls } }
    var write: Write? { state.withLock { $0.write } }

    func environment(
        variables: [String: String] = [:],
        clientInstanceID: String? = nil,
        output: OutputCapture,
        capture: Capture? = nil,
        export: CaptureExport? = nil,
        currentDirectory: URL = URL(fileURLWithPath: "/tmp", isDirectory: true),
        exportCapture: @escaping @Sendable (CaptureReference, CaptureExportOptions) async throws -> CaptureExportResult = { _, _ in
            throw outputTestError
        },
        takeDaemonNotice: @escaping @Sendable () -> DaemonCoexistence.Notice? = { nil }
    ) -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            variables: variables,
            clientInstanceID: clientInstanceID,
            daemonStatus: { .stopped },
            ensureDaemon: { throw outputTestError },
            shutdownDaemon: { throw outputTestError },
            devices: {
                self.record("devices")
                return outputDeviceList
            },
            sessions: { throw outputTestError },
            probeSession: { _ in throw outputTestError },
            listCaptures: { _, _ in
                guard let capture else { throw outputTestError }
                return CaptureListResult(captures: [capture], metadata: outputMetadata)
            },
            exportCapture: { reference, options in
                if let export { return CaptureExportResult(export: export, metadata: outputMetadata) }
                return try await exportCapture(reference, options)
            },
            readCapture: { _ in
                guard let capture else { throw outputTestError }
                return CaptureResult(capture: capture, metadata: outputMetadata)
            },
            openSessionHold: { _ in throw outputTestError },
            screenInfo: { deviceID in
                self.record("screenInfo:\(deviceID)")
                return outputScreenInfo
            },
            protectedScreen: { deviceID in
                self.record("protectedScreen:\(deviceID)")
                return ProtectedScreenResult(
                    deviceID: deviceID,
                    sessionID: "session-1",
                    generation: 1,
                    protectedScreen: ProtectedScreen(kind: .lockScreen, credential: .pin),
                    metadata: outputMetadata
                )
            },
            captureScreenImage: { deviceID in
                self.record("captureScreenImage:\(deviceID)")
                return self.screenshot
            },
            capturePerceptionSnapshot: { deviceID, applicationID in
                self.record("capturePerceptionSnapshot:\(deviceID):\(applicationID ?? "focus")")
                return outputSnapshot
            },
            captureAgentPerceptionSnapshot: { deviceID, applicationID, _ in
                self.record("captureAgentPerceptionSnapshot:\(deviceID):\(applicationID ?? "focus")")
                return outputSnapshot
            },
            currentDirectory: currentDirectory,
            writeFile: { data, destination, overwrite in
                self.state.withLock { state in
                    state.write = Write(
                        data: data,
                        destination: destination,
                        overwrite: overwrite
                    )
                }
            },
            waitForInterrupt: {},
            writeStandardOutput: { output.appendStandardOutput($0) },
            writeStandardError: { output.appendStandardError($0) },
            takeDaemonNotice: takeDaemonNotice
        )
    }

    private func record(_ call: String) {
        state.withLock { $0.calls.append(call) }
    }
}

private final class OutputCapture: Sendable {
    private struct State: Sendable {
        var standardOutput = ""
        var standardError = ""
    }

    private let state = Mutex(State())

    var standardOutput: String { state.withLock { $0.standardOutput } }
    var standardError: String { state.withLock { $0.standardError } }

    func appendStandardOutput(_ value: String) {
        state.withLock { $0.standardOutput += value }
    }

    func appendStandardError(_ value: String) {
        state.withLock { $0.standardError += value }
    }
}

private let outputTestError = TrailClientError(
    code: .internal,
    message: "Unexpected output-command test operation."
)

private let outputMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "correlation-output"
)

private let outputGeometry = ScreenGeometry(
    viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 390, height: 844),
    pixelSize: ScreenPixelSize(width: 1_170, height: 2_532),
    scale: 3,
    orientation: .portrait,
    devicePhysicalOrientation: .portrait
)

private let outputScreenInfo = ScreenInfo(
    deviceID: "ios:explicit",
    geometry: outputGeometry,
    sessionID: "session-output",
    generation: 2,
    capturedAtMonotonicNanoseconds: 50,
    metadata: outputMetadata
)

private let outputScreenshot = ScreenCapture(
    deviceID: "ios:explicit",
    png: Data("private-png-payload".utf8),
    geometry: outputGeometry,
    sha256: String(repeating: "a", count: 64),
    sessionID: "session-output",
    generation: 2,
    capturedAtMonotonicNanoseconds: 51,
    metadata: outputMetadata
)

private let outputSnapshot = PerceptionSnapshot(
    snapshotID: "snapshot-test",
    deviceID: "ios:explicit",
    applicationID: "app.example",
    geometry: outputGeometry,
    quality: .complete,
    truncated: false,
    elements: [
        PerceptionElement(
            elementID: "node-0",
            stableID: "stable-" + String(repeating: "1", count: 64),
            index: 0,
            depth: 0,
            role: .application,
            platformRole: "XCUIElementTypeApplication",
            label: "Example",
            frameInScreenPoints: outputGeometry.viewportInScreenPoints,
            enabled: true
        ),
        PerceptionElement(
            elementID: "node-1",
            stableID: "stable-" + String(repeating: "2", count: 64),
            parentElementID: "node-0",
            index: 1,
            depth: 1,
            role: .button,
            platformRole: "XCUIElementTypeButton",
            accessibilityIdentifier: "continue-button",
            label: "Continue",
            frameInScreenPoints: ScreenRect(x: 20, y: 700, width: 350, height: 44),
            enabled: true
        ),
    ],
    sessionID: "session-output",
    generation: 2,
    mutationSequence: 1,
    capturedAtMonotonicNanoseconds: 52,
    semanticFingerprint: String(repeating: "3", count: 64),
    metadata: outputMetadata
)

private let outputDeviceList = DeviceList(
    devices: [
        outputDevice(id: "ios:explicit"),
        outputDevice(id: "ios:environment"),
    ],
    diagnostics: [],
    metadata: outputMetadata
)

private func outputDevice(id: String) -> DeviceDescriptor {
    DeviceDescriptor(
        deviceID: id,
        reference: String(id.prefix(7)),
        platform: .ios,
        environment: .simulator,
        name: id,
        runtime: "iOS 27.2",
        observedState: .started,
        bootIdentity: "boot-\(id)",
        sessionReadiness: .ready,
        diagnostic: nil,
        observedMonotonicNanoseconds: 10
    )
}

private func decodeOutputObject(_ json: String) throws -> [String: Any] {
    let data = try #require(json.data(using: .utf8))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func flatPNG(width: Int, height: Int) throws -> Data {
    let context = try #require(
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    )
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let destination = try #require(
        CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
    )
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
}
