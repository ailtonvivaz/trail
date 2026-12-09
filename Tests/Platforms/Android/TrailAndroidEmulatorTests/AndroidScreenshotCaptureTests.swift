import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite("Android screenshot capture")
struct AndroidScreenshotCaptureTests {
    @Test("Uses the lossless Emulator host PNG by default and removes its private directory")
    func capturesHostPNG() async throws {
        let png = Self.png(width: 2, height: 3, suffix: Data([0x00, 0x0D, 0x0A, 0x7F]))
        let host = HostWritingAndroidScreenshotExecutor(png: png)
        let fallback = ScriptedAndroidScreenshotExecutor(results: [])
        let capturer = AndroidScreenshotCapturer(
            hostExecutor: host,
            fallbackExecutor: fallback
        )

        let screenshot = try await capturer.capture(
            adbPath: "/sdk/platform-tools/adb",
            serial: "emulator-5554",
            runnerGeometry: try Self.geometry(width: 2, height: 3),
            timeoutNanoseconds: 1_000_000_000
        )

        #expect(screenshot.png == png)
        #expect(await fallback.commands.isEmpty)
        let command = try #require(await host.commands.first)
        #expect(Array(command.arguments.prefix(7)) == [
            "-s", "emulator-5554", "emu", "screenrecord",
            "screenshot", "--display", "0",
        ])
        let directory = try #require(command.arguments.last)
        #expect(directory.contains("trail-android-screenshot-"))
        #expect(!FileManager.default.fileExists(atPath: directory))
    }

    @Test("Falls back to logical ADB only when the Emulator host command is unavailable")
    func fallsBackWhenHostUnavailable() async throws {
        let png = Self.png(width: 2, height: 3)
        let host = ScriptedAndroidScreenshotExecutor(results: [
            .success(AndroidScreenshotCommandResult(
                termination: .exited(1),
                standardOutput: Data(),
                standardError: Data("KO: unknown command".utf8)
            )),
        ])
        let fallback = ScriptedAndroidScreenshotExecutor(results: [
            .success(.success(stdout: png)),
        ])
        let capturer = AndroidScreenshotCapturer(
            hostExecutor: host,
            fallbackExecutor: fallback,
            debugLog: { _, _ in }
        )

        let screenshot = try await capturer.capture(
            adbPath: "adb",
            serial: "emulator-5554",
            runnerGeometry: try Self.geometry(width: 2, height: 3),
            timeoutNanoseconds: 1_000_000_000
        )

        #expect(screenshot.png == png)
        #expect(await host.commands.count == 1)
        let fallbackCommand = try #require(await fallback.commands.first)
        #expect(fallbackCommand.arguments == [
            "-s", "emulator-5554", "exec-out", "screencap", "-p",
        ])
    }

    @Test("An interface turned from the hold is captured in the guest, never by the host")
    func turnedInterfaceSkipsTheHost() async throws {
        // Held in portrait, the interface kept landscape: the host would draw it on its side.
        let host = HostWritingAndroidScreenshotExecutor(png: Self.png(width: 2, height: 3))
        let upright = Self.png(width: 3, height: 2)
        let fallback = ScriptedAndroidScreenshotExecutor(results: [
            .success(.success(stdout: upright)),
        ])
        let capturer = AndroidScreenshotCapturer(
            hostExecutor: host,
            fallbackExecutor: fallback,
            debugLog: { _, _ in }
        )

        let screenshot = try await capturer.capture(
            adbPath: "adb",
            serial: "emulator-5554",
            runnerGeometry: try Self.singlePanel(width: 3, height: 2, held: .portrait, surfaceRotation: 1),
            timeoutNanoseconds: 1_000_000_000
        )

        #expect(screenshot.png == upright)
        #expect(await host.commands.isEmpty)
        let fallbackCommand = try #require(await fallback.commands.first)
        #expect(fallbackCommand.arguments == [
            "-s", "emulator-5554", "exec-out", "screencap", "-p",
        ])
    }

    @Test("With the hold unknown, a host capture on its side is taken again from the guest")
    func unknownHoldSidewaysHostFallsBack() async throws {
        let host = HostWritingAndroidScreenshotExecutor(png: Self.png(width: 2, height: 3))
        let upright = Self.png(width: 3, height: 2)
        let fallback = ScriptedAndroidScreenshotExecutor(results: [
            .success(.success(stdout: upright)),
        ])
        let capturer = AndroidScreenshotCapturer(
            hostExecutor: host,
            fallbackExecutor: fallback,
            debugLog: { _, _ in }
        )

        let screenshot = try await capturer.capture(
            adbPath: "adb",
            serial: "emulator-5554",
            runnerGeometry: try Self.singlePanel(width: 3, height: 2, held: nil, surfaceRotation: 1),
            timeoutNanoseconds: 1_000_000_000
        )

        #expect(screenshot.png == upright)
        #expect(await host.commands.count == 1)
    }

    @Test("The host shows the interface only when the hold is the one its turn stands for")
    func hostViewFollowsTheHold() throws {
        typealias Capturer = AndroidScreenshotCapturer
        // A real phone: landscapeLeft ⇔ ROTATION_90, landscapeRight ⇔ ROTATION_270.
        #expect(Capturer.hostView(try Self.singlePanel(width: 2, height: 3, held: .portrait, surfaceRotation: 0)) == .interface)
        #expect(Capturer.hostView(try Self.singlePanel(width: 3, height: 2, held: .landscapeLeft, surfaceRotation: 1)) == .interface)
        #expect(Capturer.hostView(try Self.singlePanel(width: 3, height: 2, held: .landscapeRight, surfaceRotation: 3)) == .interface)
        // Kept landscape held in portrait, kept portrait held sideways, a half turn apart.
        #expect(Capturer.hostView(try Self.singlePanel(width: 3, height: 2, held: .portrait, surfaceRotation: 1)) == .turned)
        #expect(Capturer.hostView(try Self.singlePanel(width: 2, height: 3, held: .landscapeLeft, surfaceRotation: 0)) == .turned)
        #expect(Capturer.hostView(try Self.singlePanel(width: 2, height: 3, held: .portrait, surfaceRotation: 2)) == .turned)
        #expect(Capturer.hostView(try Self.singlePanel(width: 2, height: 3, held: .faceUp, surfaceRotation: 0)) == .holdUnknown)
        // A foldable's cover keeps portrait held sideways (measured on pixel_fold).
        let cover = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 2, height: 3),
            pixelSize: ScreenPixelSize(width: 2, height: 3),
            scale: 1,
            devicePhysicalOrientation: .landscapeLeft,
            display: ScreenDisplay(
                identifier: 1,
                panelCount: 2,
                posture: .folded,
                nativePixelSize: ScreenPixelSize(width: 2, height: 3),
                contentRotation: 0
            )
        )
        #expect(Capturer.hostView(cover) == .turned)
        // No display: the host as before, checked against the geometry.
        #expect(Capturer.hostView(try Self.geometry(width: 3, height: 2)) == .interface)
    }

    @Test("Falls back when the Emulator host subprocess cannot be started")
    func fallsBackWhenHostSubprocessIsUnavailable() async throws {
        let png = Self.png(width: 2, height: 3)
        let host = ScriptedAndroidScreenshotExecutor(results: [
            .failure(.subprocessFailed),
        ])
        let fallback = ScriptedAndroidScreenshotExecutor(results: [
            .success(.success(stdout: png)),
        ])
        let capturer = AndroidScreenshotCapturer(
            hostExecutor: host,
            fallbackExecutor: fallback,
            debugLog: { _, _ in }
        )

        let screenshot = try await capturer.capture(
            adbPath: "adb",
            serial: "emulator-5554",
            runnerGeometry: try Self.geometry(width: 2, height: 3),
            timeoutNanoseconds: 1_000_000_000
        )

        #expect(screenshot.png == png)
        #expect(await host.commands.count == 1)
        #expect(await fallback.commands.count == 1)
    }

    @Test("Never hides incoherent host PNG bytes behind the logical fallback")
    func hostProtocolFailureDoesNotFallback() async throws {
        let host = HostWritingAndroidScreenshotExecutor(png: Data([0x00, 0x0D, 0x0A]))
        let fallback = ScriptedAndroidScreenshotExecutor(results: [])
        let capturer = AndroidScreenshotCapturer(
            hostExecutor: host,
            fallbackExecutor: fallback
        )

        do {
            _ = try await capturer.capture(
                adbPath: "adb",
                serial: "emulator-5554",
                runnerGeometry: try Self.geometry(width: 2, height: 3),
                timeoutNanoseconds: 1_000_000_000
            )
            Issue.record("Expected the incoherent host PNG to fail")
        } catch let error as TrailError {
            #expect(error.code == .protocolMismatch)
            #expect(error.details.contains(
                .init(key: "reason", value: "screenshot_png_header_invalid")
            ))
        }
        #expect(await fallback.commands.isEmpty)
    }

    @Test("Never hides host geometry incoherence behind the logical fallback")
    func hostGeometryMismatchDoesNotFallback() async throws {
        let host = HostWritingAndroidScreenshotExecutor(png: Self.png(width: 3, height: 2))
        let fallback = ScriptedAndroidScreenshotExecutor(results: [])
        let capturer = AndroidScreenshotCapturer(
            hostExecutor: host,
            fallbackExecutor: fallback
        )

        do {
            _ = try await capturer.capture(
                adbPath: "adb",
                serial: "emulator-5554",
                runnerGeometry: try Self.geometry(width: 2, height: 3),
                timeoutNanoseconds: 1_000_000_000
            )
            Issue.record("Expected the host geometry mismatch to fail")
        } catch let error as TrailError {
            #expect(error.code == .protocolMismatch)
            #expect(error.details.contains(
                .init(key: "reason", value: "screenshot_pixel_size_mismatch")
            ))
        }
        #expect(await fallback.commands.isEmpty)
    }

    @Test("Host timeout propagates without starting the logical fallback")
    func hostTimeoutDoesNotFallback() async throws {
        let host = ScriptedAndroidScreenshotExecutor(results: [.failure(.timedOut)])
        let fallback = ScriptedAndroidScreenshotExecutor(results: [])
        let capturer = AndroidScreenshotCapturer(
            hostExecutor: host,
            fallbackExecutor: fallback
        )

        do {
            _ = try await capturer.capture(
                adbPath: "adb",
                serial: "emulator-5554",
                runnerGeometry: try Self.geometry(width: 2, height: 3),
                timeoutNanoseconds: 1_000_000_000
            )
            Issue.record("Expected host screenshot timeout")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
        }
        #expect(await fallback.commands.isEmpty)
    }

    @Test("Host cancellation propagates without starting the logical fallback")
    func hostCancellationDoesNotFallback() async throws {
        let host = BlockingAndroidScreenshotExecutor()
        let fallback = ScriptedAndroidScreenshotExecutor(results: [])
        let capturer = AndroidScreenshotCapturer(
            hostExecutor: host,
            fallbackExecutor: fallback
        )
        let task = Task {
            try await capturer.capture(
                adbPath: "adb",
                serial: "emulator-5554",
                runnerGeometry: try Self.geometry(width: 2, height: 3),
                timeoutNanoseconds: 10_000_000_000
            )
        }
        await host.waitForStart()
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected host screenshot cancellation")
        } catch is CancellationError {
            // Expected: cancellation must not start a second screenshot source.
        }
        #expect(await fallback.commands.isEmpty)
    }

    @Test("Prefers the Emulator's gRPC host frame: it follows a foldable's lit panel")
    func capturesGRPCHostFrame() async throws {
        let png = Self.png(width: 2, height: 3)
        let frames = ScriptedHostFrameCapture(results: [.success(png)])
        let host = ScriptedAndroidScreenshotExecutor(results: [])
        let fallback = ScriptedAndroidScreenshotExecutor(results: [])
        let capturer = AndroidScreenshotCapturer(
            hostFrameCapture: frames,
            hostExecutor: host,
            fallbackExecutor: fallback,
            debugLog: { _, _ in }
        )

        let screenshot = try await capturer.capture(
            adbPath: "adb",
            serial: "emulator-5560",
            runnerGeometry: try Self.geometry(width: 2, height: 3),
            timeoutNanoseconds: 1_000_000_000
        )

        #expect(screenshot.png == png)
        #expect(await frames.serials == ["emulator-5560"])
        #expect(await host.commands.isEmpty)
        #expect(await fallback.commands.isEmpty)
    }

    @Test(
        "Continues with the console bridge when no gRPC frame is available",
        arguments: [false, true]
    )
    func grpcUnavailableUsesConsole(transportFails: Bool) async throws {
        let png = Self.png(width: 2, height: 3)
        let frames = ScriptedHostFrameCapture(results: [
            transportFails
                ? .failure(TrailError(code: .hostTransportUnavailable, message: "refused", retryable: true))
                : .success(nil),
        ])
        let host = HostWritingAndroidScreenshotExecutor(png: png)
        let events = EventRecorder()
        let capturer = AndroidScreenshotCapturer(
            hostFrameCapture: frames,
            hostExecutor: host,
            fallbackExecutor: ScriptedAndroidScreenshotExecutor(results: []),
            debugLog: { event, _ in events.record(event) }
        )

        let screenshot = try await capturer.capture(
            adbPath: "adb",
            serial: "emulator-5560",
            runnerGeometry: try Self.geometry(width: 2, height: 3),
            timeoutNanoseconds: 1_000_000_000
        )

        #expect(screenshot.png == png)
        #expect(await host.commands.count == 1)
        #expect(events.events.contains("android_screenshot_host_frame_unavailable"))
    }

    @Test("A gRPC deadline ends the capture without starting the console bridge")
    func grpcTimeoutDoesNotFallback() async throws {
        let frames = ScriptedHostFrameCapture(results: [
            .failure(TrailError(code: .timeout, message: "deadline", retryable: true)),
        ])
        let host = ScriptedAndroidScreenshotExecutor(results: [])
        let capturer = AndroidScreenshotCapturer(
            hostFrameCapture: frames,
            hostExecutor: host,
            fallbackExecutor: ScriptedAndroidScreenshotExecutor(results: []),
            debugLog: { _, _ in }
        )

        do {
            _ = try await capturer.capture(
                adbPath: "adb",
                serial: "emulator-5560",
                runnerGeometry: try Self.geometry(width: 2, height: 3),
                timeoutNanoseconds: 1_000_000_000
            )
            Issue.record("Expected the gRPC deadline to end the capture")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
        }
        #expect(await host.commands.isEmpty)
    }

    @Test("Never hides an incoherent gRPC frame behind the console bridge")
    func grpcGeometryMismatchDoesNotFallback() async throws {
        let frames = ScriptedHostFrameCapture(results: [.success(Self.png(width: 3, height: 2))])
        let host = ScriptedAndroidScreenshotExecutor(results: [])
        let capturer = AndroidScreenshotCapturer(
            hostFrameCapture: frames,
            hostExecutor: host,
            fallbackExecutor: ScriptedAndroidScreenshotExecutor(results: []),
            debugLog: { _, _ in }
        )

        do {
            _ = try await capturer.capture(
                adbPath: "adb",
                serial: "emulator-5560",
                runnerGeometry: try Self.geometry(width: 2, height: 3),
                timeoutNanoseconds: 1_000_000_000
            )
            Issue.record("Expected a geometry mismatch")
        } catch let error as TrailError {
            #expect(error.details.contains(.init(key: "reason", value: "screenshot_pixel_size_mismatch")))
        }
        #expect(await host.commands.isEmpty)
    }

    @Test("With several displays the logical capture names the default display's physical id")
    func logicalCaptureWithMultipleDisplays() async throws {
        let png = Self.png(width: 2, height: 3)
        var noticed = Data("[Warning] Multiple displays were found, but no display id was specified! ".utf8)
        noticed.append(png)
        let dumpsys = """
          Display 0:
            mDisplayId=0
            mPrimaryDisplayDevice=Built-in Screen(local:4619827551948147201)
            mIsEnabled=true
          Display 1:
            mDisplayId=1
            mPrimaryDisplayDevice=Built-in Screen(local:4619827259835644672)
            mIsEnabled=false
        """
        let executor = ScriptedAndroidScreenshotExecutor(results: [
            .success(.success(stdout: noticed)),
            .success(.success(stdout: Data(dumpsys.utf8))),
            .success(.success(stdout: png)),
        ])
        let capturer = AndroidScreenshotCapturer(executor: executor)

        let screenshot = try await capturer.capture(
            adbPath: "adb",
            serial: "emulator-5560",
            runnerGeometry: try Self.geometry(width: 2, height: 3),
            timeoutNanoseconds: 1_000_000_000
        )

        #expect(screenshot.png == png)
        let commands = await executor.commands.map(\.arguments)
        #expect(commands == [
            ["-s", "emulator-5560", "exec-out", "screencap", "-p"],
            ["-s", "emulator-5560", "exec-out", "dumpsys", "display"],
            ["-s", "emulator-5560", "exec-out", "screencap", "-d", "4619827551948147201", "-p"],
        ])
    }

    @Test("An untrusted host capture (fold guest diverged) goes straight to the lit panel in the guest")
    func untrustedHostCaptureUsesDefaultDisplay() async throws {
        let png = Self.png(width: 2, height: 3)
        let dumpsys = """
          Display 0:
            mPrimaryDisplayDevice=Built-in Screen(local:4619827551948147201)
        """
        let frames = ScriptedHostFrameCapture(results: [])
        let host = ScriptedAndroidScreenshotExecutor(results: [])
        let fallback = ScriptedAndroidScreenshotExecutor(results: [
            .success(.success(stdout: Data(dumpsys.utf8))),
            .success(.success(stdout: png)),
        ])
        let capturer = AndroidScreenshotCapturer(
            hostFrameCapture: frames,
            hostExecutor: host,
            fallbackExecutor: fallback,
            debugLog: { _, _ in }
        )
        let display = try ScreenDisplay(
            identifier: 1,
            panelCount: 2,
            posture: .folded,
            nativePixelSize: ScreenPixelSize(width: 2, height: 3),
            contentRotation: 0
        )
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 2, height: 3),
            pixelSize: ScreenPixelSize(width: 2, height: 3),
            scale: 1,
            display: display
        )

        let screenshot = try await capturer.capture(
            adbPath: "adb",
            serial: "emulator-5560",
            runnerGeometry: geometry,
            timeoutNanoseconds: 1_000_000_000,
            hostCaptureTrusted: false
        )

        #expect(screenshot.png == png)
        #expect(screenshot.geometry.display == display)
        #expect(await frames.serials.isEmpty)
        #expect(await host.commands.isEmpty)
        #expect(await fallback.commands.map(\.arguments) == [
            ["-s", "emulator-5560", "exec-out", "dumpsys", "display"],
            ["-s", "emulator-5560", "exec-out", "screencap", "-d", "4619827551948147201", "-p"],
        ])
    }

    @Test("Reads the physical device behind logical display 0, not the first one listed")
    func parsesDefaultDisplayPhysicalID() {
        let output = """
          Display 3:
            mPrimaryDisplayDevice=Built-in Screen(local:111)
          Display 0:
            mDisplayId=0
            mPrimaryDisplayDevice=Built-in Screen(local:222)
        """
        #expect(AndroidScreenshotCapturer.defaultDisplayPhysicalID(fromDumpsysDisplay: output) == "222")
        #expect(AndroidScreenshotCapturer.defaultDisplayPhysicalID(fromDumpsysDisplay: "  Display 0:\n") == nil)
    }

    @Test("Preserves binary PNG bytes including NUL and CRLF, derives geometry, and hashes bytes")
    func capturesBinaryPNG() async throws {
        let png = Self.png(width: 2, height: 3, suffix: Data([0x00, 0x0D, 0x0A, 0x7F]))
        let executor = ScriptedAndroidScreenshotExecutor(results: [
            .success(.success(stdout: png)),
        ])
        let capturer = AndroidScreenshotCapturer(executor: executor)
        let geometry = try Self.geometry(width: 2, height: 3)

        let screenshot = try await capturer.capture(
            adbPath: "/sdk/platform-tools/adb",
            serial: "emulator-5554",
            runnerGeometry: geometry,
            timeoutNanoseconds: 1_000_000_000
        )

        #expect(screenshot.png == png)
        #expect(screenshot.geometry == geometry)
        #expect(screenshot.sha256 == "ece464b1c53b75a07bf3b6a1ab85c1ea24c5072affecbbe6e543bd07dec634fa")
        let command = try #require(await executor.commands.first)
        #expect(command.executable == "/sdk/platform-tools/adb")
        #expect(command.arguments == ["-s", "emulator-5554", "exec-out", "screencap", "-p"])
        #expect(command.standardOutputLimitBytes == ScreenOutputLimits.maximumScreenshotBytes)
        #expect(command.standardErrorLimitBytes == AndroidScreenshotCaptureLimits.maximumStandardErrorBytes)
    }

    @Test("Rejects a malformed PNG header as a retryable read-only protocol failure")
    func rejectsMalformedPNG() async throws {
        let error = await Self.captureError(
            result: .success(stdout: Data([0x00, 0x0D, 0x0A]))
        )

        #expect(error.code == .protocolMismatch)
        #expect(error.retryable)
        #expect(error.details.contains(.init(key: "reason", value: "screenshot_png_header_invalid")))
    }

    @Test("Rejects an output-limit failure instead of accepting a truncated PNG")
    func rejectsOutputLimitFailure() async throws {
        let executor = ScriptedAndroidScreenshotExecutor(results: [
            .failure(.outputLimitExceeded),
        ])
        let capturer = AndroidScreenshotCapturer(executor: executor)

        do {
            _ = try await capturer.capture(
                adbPath: "adb",
                serial: "emulator-5554",
                runnerGeometry: try Self.geometry(width: 2, height: 3),
                timeoutNanoseconds: 1_000_000_000
            )
            Issue.record("Expected the bounded screenshot capture to fail")
        } catch let error as TrailError {
            #expect(error.code == .protocolMismatch)
            #expect(error.retryable)
            #expect(error.details.contains(.init(key: "reason", value: "screenshot_output_exceeded_limit")))
        }
    }

    @Test("Rejects a nonzero ADB exit even if stdout resembles a PNG")
    func rejectsNonzeroExit() async throws {
        let error = await Self.captureError(
            result: AndroidScreenshotCommandResult(
                termination: .exited(1),
                standardOutput: Self.png(width: 2, height: 3),
                standardError: Data("device offline".utf8)
            )
        )

        #expect(error.code == .hostTransportUnavailable)
        #expect(error.retryable)
        #expect(error.details.contains(.init(key: "termination", value: "exited:1")))
    }

    @Test("Maps an executor deadline to a retryable timeout")
    func mapsTimeout() async throws {
        let executor = ScriptedAndroidScreenshotExecutor(results: [
            .failure(.timedOut),
        ])
        let capturer = AndroidScreenshotCapturer(executor: executor)

        do {
            _ = try await capturer.capture(
                adbPath: "adb",
                serial: "emulator-5554",
                runnerGeometry: try Self.geometry(width: 2, height: 3),
                timeoutNanoseconds: 1
            )
            Issue.record("Expected screenshot timeout")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
            #expect(error.retryable)
        }
    }

    @Test("Rejects PNG dimensions that diverge from Runner geometry")
    func rejectsGeometryMismatch() async throws {
        let error = await Self.captureError(
            result: .success(stdout: Self.png(width: 3, height: 2))
        )

        #expect(error.code == .protocolMismatch)
        #expect(error.retryable)
        #expect(error.details.contains(.init(key: "reason", value: "screenshot_pixel_size_mismatch")))
    }

    @Test("Cancellation is propagated without translating it into a screenshot result")
    func propagatesCancellation() async throws {
        let executor = BlockingAndroidScreenshotExecutor()
        let capturer = AndroidScreenshotCapturer(executor: executor)
        let task = Task {
            try await capturer.capture(
                adbPath: "adb",
                serial: "emulator-5554",
                runnerGeometry: try Self.geometry(width: 2, height: 3),
                timeoutNanoseconds: 10_000_000_000
            )
        }
        await executor.waitForStart()
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected cancellation")
        } catch is CancellationError {
            // Expected: capture must not convert cancellation into a retry or a result.
        }
    }

    private static func captureError(
        result: AndroidScreenshotCommandResult
    ) async -> TrailError {
        let executor = ScriptedAndroidScreenshotExecutor(results: [.success(result)])
        let capturer = AndroidScreenshotCapturer(executor: executor)
        do {
            _ = try await capturer.capture(
                adbPath: "adb",
                serial: "emulator-5554",
                runnerGeometry: try geometry(width: 2, height: 3),
                timeoutNanoseconds: 1_000_000_000
            )
            Issue.record("Expected screenshot capture to fail")
        } catch let error as TrailError {
            return error
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        return TrailError(code: .internal, message: "Screenshot test did not produce a TrailError.")
    }

    private static func singlePanel(
        width: Int,
        height: Int,
        held: DevicePhysicalOrientation?,
        surfaceRotation: Int
    ) throws -> ScreenGeometry {
        try AndroidSingleDisplay.geometry(
            ScreenGeometry(
                viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: Double(width), height: Double(height)),
                pixelSize: ScreenPixelSize(width: width, height: height),
                scale: 1,
                devicePhysicalOrientation: held
            ),
            surfaceRotation: surfaceRotation
        )
    }

    private static func geometry(width: Int, height: Int) throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0,
                y: 0,
                width: Double(width),
                height: Double(height)
            ),
            pixelSize: ScreenPixelSize(width: width, height: height),
            scale: 1
        )
    }

    private static func png(width: UInt32, height: UInt32, suffix: Data = Data()) -> Data {
        var png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        png.append(contentsOf: [0, 0, 0, 13])
        png.append(Data("IHDR".utf8))
        png.append(bigEndianBytes(width))
        png.append(bigEndianBytes(height))
        png.append(suffix)
        return png
    }

    private static func bigEndianBytes(_ value: UInt32) -> Data {
        var value = value.bigEndian
        return Data(bytes: &value, count: MemoryLayout<UInt32>.size)
    }
}

private actor ScriptedHostFrameCapture: AndroidHostFrameCapturing {
    private var results: [Result<Data?, TrailError>]
    private(set) var serials: [String] = []

    init(results: [Result<Data?, TrailError>]) {
        self.results = results
    }

    func png(serial: String, timeoutNanoseconds: UInt64) async throws -> Data? {
        serials.append(serial)
        guard !results.isEmpty else { return nil }
        return try results.removeFirst().get()
    }
}

private final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    func record(_ event: String) {
        lock.withLock { recorded.append(event) }
    }

    var events: [String] { lock.withLock { recorded } }
}

private actor HostWritingAndroidScreenshotExecutor: AndroidScreenshotCommandExecuting {
    private let png: Data
    private(set) var commands: [AndroidScreenshotCommand] = []

    init(png: Data) {
        self.png = png
    }

    func run(
        _ command: AndroidScreenshotCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidScreenshotCommandResult {
        commands.append(command)
        guard let directory = command.arguments.last else {
            throw AndroidScreenshotCommandExecutionError.subprocessFailed
        }
        try png.write(
            to: URL(fileURLWithPath: directory)
                .appendingPathComponent("Screenshot_test.png"),
            options: .atomic
        )
        return .success(stdout: Data("OK\r\n".utf8))
    }
}

private actor ScriptedAndroidScreenshotExecutor: AndroidScreenshotCommandExecuting {
    private var results: [Result<AndroidScreenshotCommandResult, AndroidScreenshotCommandExecutionError>]
    private(set) var commands: [AndroidScreenshotCommand] = []

    init(results: [Result<AndroidScreenshotCommandResult, AndroidScreenshotCommandExecutionError>]) {
        self.results = results
    }

    func run(
        _ command: AndroidScreenshotCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidScreenshotCommandResult {
        commands.append(command)
        guard !results.isEmpty else {
            throw AndroidScreenshotCommandExecutionError.subprocessFailed
        }
        return try results.removeFirst().get()
    }
}

private actor BlockingAndroidScreenshotExecutor: AndroidScreenshotCommandExecuting {
    private var started = false
    private var startWaiter: CheckedContinuation<Void, Never>?

    func run(
        _ command: AndroidScreenshotCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidScreenshotCommandResult {
        started = true
        startWaiter?.resume()
        startWaiter = nil
        try await Task.sleep(nanoseconds: .max)
        throw AndroidScreenshotCommandExecutionError.subprocessFailed
    }

    func waitForStart() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            startWaiter = continuation
        }
    }
}

private extension AndroidScreenshotCommandResult {
    static func success(
        stdout: Data,
        stderr: Data = Data()
    ) -> Self {
        Self(
            termination: .exited(0),
            standardOutput: stdout,
            standardError: stderr
        )
    }
}
