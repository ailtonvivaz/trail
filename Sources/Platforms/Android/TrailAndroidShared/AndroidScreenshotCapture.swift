import Crypto
import Foundation
import Subprocess
import TrailRuntime

/// The Emulator's own host composition of the default display, read as one PNG.
///
/// Like the console bridge (`emu screenrecord screenshot`) it includes FLAG_SECURE windows, but it
/// also follows a Pixel Fold's lit panel: folded, the console still composes display 0 at the inner
/// panel's size and stretches the cover into it, while the gRPC frame is the cover itself.
package protocol AndroidHostFrameCapturing: Sendable {
    /// One PNG of the default display, or nil when this Emulator has no control endpoint Trail can
    /// reach (not started by Trail) or reports the display inactive. Transport failures throw.
    func png(serial: String, timeoutNanoseconds: UInt64) async throws -> Data?
}

/// Captures the Android Emulator host framebuffer and validates it against the geometry already
/// observed from the authenticated Runner. The host composition comes first from the Emulator's
/// gRPC endpoint (it follows a Pixel Fold's lit panel), then from the console bridge to the same
/// EmulatorController capture when no endpoint is reachable. A logical `adb screencap` is retained
/// only for an emulator whose host capture is genuinely unavailable; incoherent host bytes never
/// fall through to a second source.
public struct AndroidScreenshotCapturer: Sendable {
    package typealias DebugLog = @Sendable (_ event: String, _ context: [String: String]) -> Void

    private struct HostUnavailable: Error, Sendable {
        let reason: String
        let termination: String?
    }

    private let hostFrameCapture: (any AndroidHostFrameCapturing)?
    private let hostExecutor: (any AndroidScreenshotCommandExecuting)?
    private let fallbackExecutor: any AndroidScreenshotCommandExecuting
    private let clock: any RuntimeClock
    private let debugLog: DebugLog
    /// A physical device has no host composition: the guest's `screencap` is the only source and
    /// it already shows the interface upright, whatever the hold.
    private let guestOnly: Bool

    /// Production initializer. Both finite commands share one stateless executor, while the
    /// distinction between host and fallback remains private to this capability.
    public init() {
        let executor = AndroidSubprocessScreenshotCommandExecutor()
        // The gRPC host frame comes per call from the Session that owns the connection.
        hostFrameCapture = nil
        hostExecutor = executor
        fallbackExecutor = executor
        clock = ContinuousRuntimeClock()
        debugLog = Self.defaultDebugLog
        guestOnly = false
    }

    /// Injectable legacy seam used by focused consumers and tests of the logical PNG validator.
    /// Production construction uses ``init()`` and always attempts the host source first.
    public init(
        executor: any AndroidScreenshotCommandExecuting
    ) {
        hostFrameCapture = nil
        hostExecutor = nil
        fallbackExecutor = executor
        clock = ContinuousRuntimeClock()
        debugLog = Self.defaultDebugLog
        guestOnly = false
    }

    package init(
        hostFrameCapture: (any AndroidHostFrameCapturing)? = nil,
        hostExecutor: any AndroidScreenshotCommandExecuting,
        fallbackExecutor: any AndroidScreenshotCommandExecuting,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        debugLog: @escaping DebugLog = Self.defaultDebugLog
    ) {
        self.hostFrameCapture = hostFrameCapture
        self.hostExecutor = hostExecutor
        self.fallbackExecutor = fallbackExecutor
        self.clock = clock
        self.debugLog = debugLog
        guestOnly = false
    }

    /// The capture of a physical device: `adb exec-out screencap` only, never a host frame.
    package init(
        guestExecutor: any AndroidScreenshotCommandExecuting,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        debugLog: @escaping DebugLog = Self.defaultDebugLog
    ) {
        hostFrameCapture = nil
        hostExecutor = nil
        fallbackExecutor = guestExecutor
        self.clock = clock
        self.debugLog = debugLog
        guestOnly = true
    }

    /// `hostCaptureTrusted` false (a foldable whose guest lights a panel its hinge does not
    /// explain) skips the Emulator's own composition, which then draws the panel at the wrong size,
    /// and captures the lit panel in the guest by its physical id.
    public func capture(
        adbPath: String,
        serial: String,
        runnerGeometry: ScreenGeometry,
        timeoutNanoseconds: UInt64,
        hostCaptureTrusted: Bool = true
    ) async throws -> PlatformScreenshot {
        try await capture(
            adbPath: adbPath,
            serial: serial,
            runnerGeometry: runnerGeometry,
            timeoutNanoseconds: timeoutNanoseconds,
            hostCaptureTrusted: hostCaptureTrusted,
            hostFrame: nil
        )
    }

    /// `hostFrame` is the caller's gRPC host frame (a Session's own connection); nil uses the one
    /// this capturer was built with.
    package func capture(
        adbPath: String,
        serial: String,
        runnerGeometry: ScreenGeometry,
        timeoutNanoseconds: UInt64,
        hostCaptureTrusted: Bool,
        hostFrame: (any AndroidHostFrameCapturing)?
    ) async throws -> PlatformScreenshot {
        let hostFrameCapture = hostFrame ?? self.hostFrameCapture
        try Task.checkCancellation()
        guard !adbPath.isEmpty, !serial.isEmpty, timeoutNanoseconds > 0 else {
            throw TrailError(
                code: .invalidArgument,
                message: "Android screenshot capture requires an ADB path, device serial, and positive deadline."
            )
        }
        guard let expectedPixelSize = runnerGeometry.pixelSize else {
            throw readOnlyProtocolFailure(reason: "runner_geometry_missing_pixel_size")
        }

        do {
            var png: Data
            let deadline = Self.addingClamped(timeoutNanoseconds, to: clock.now())
            let hostView: HostView = guestOnly ? .interface : Self.hostView(runnerGeometry)
            // The first source that runs gets the whole budget; later ones what remains of it.
            let firstSourceRan = hostView != .turned && hostCaptureTrusted && hostFrameCapture != nil
            if hostView == .turned {
                // The Emulator draws its host captures as the device is HELD: an interface turned
                // apart from the hold (an app that keeps landscape on a device held in portrait)
                // would arrive on its side. The guest's own capture is the interface upright.
                debugLog(
                    "android_screenshot_host_skipped",
                    [
                        "reason": "interface_turned_from_hold",
                        "contentRotation": runnerGeometry.display.map { String($0.contentRotation) } ?? "none",
                        "held": runnerGeometry.devicePhysicalOrientation?.rawValue ?? "unknown",
                    ]
                )
                png = try await captureLogicalPNG(
                    adbPath: adbPath,
                    serial: serial,
                    timeoutNanoseconds: timeoutNanoseconds,
                    // A foldable's guest capture names the lit panel, the default display.
                    forceDefaultDisplay: runnerGeometry.display?.isFoldable == true
                )
            } else if !hostCaptureTrusted {
                debugLog("android_screenshot_host_untrusted", ["reason": "fold_guest_diverged"])
                png = try await captureLogicalPNG(
                    adbPath: adbPath,
                    serial: serial,
                    timeoutNanoseconds: timeoutNanoseconds,
                    forceDefaultDisplay: true
                )
            } else if let framePNG = try await captureHostFrame(
                hostFrameCapture,
                serial: serial,
                timeoutNanoseconds: timeoutNanoseconds
            ) {
                png = framePNG
            } else if let hostExecutor {
                do {
                    png = try await captureHostPNG(
                        executor: hostExecutor,
                        adbPath: adbPath,
                        serial: serial,
                        timeoutNanoseconds: try remainingNanoseconds(until: deadline)
                    )
                } catch let unavailable as HostUnavailable {
                    debugLog(
                        "android_screenshot_host_unavailable",
                        [
                            "reason": unavailable.reason,
                            "termination": unavailable.termination ?? "none",
                        ]
                    )
                    png = try await captureLogicalPNG(
                        adbPath: adbPath,
                        serial: serial,
                        timeoutNanoseconds: try remainingNanoseconds(until: deadline)
                    )
                }
            } else {
                png = try await captureLogicalPNG(
                    adbPath: adbPath,
                    serial: serial,
                    timeoutNanoseconds: firstSourceRan
                        ? try remainingNanoseconds(until: deadline)
                        : timeoutNanoseconds
                )
            }
            if hostView == .holdUnknown, hostCaptureTrusted, try isTransposed(png, expected: expectedPixelSize) {
                // The hold is unknown (a locked Session reads the geometry over ADB): the host's
                // capture on its side is the interface turned from the hold.
                debugLog(
                    "android_screenshot_host_frame_turned",
                    ["expected": "\(expectedPixelSize.width)x\(expectedPixelSize.height)"]
                )
                png = try await captureLogicalPNG(
                    adbPath: adbPath,
                    serial: serial,
                    timeoutNanoseconds: try remainingNanoseconds(until: deadline),
                    forceDefaultDisplay: runnerGeometry.display?.isFoldable == true
                )
            }
            try Task.checkCancellation()

            let pngPixelSize: ScreenPixelSize
            do {
                pngPixelSize = try PNGHeader.pixelSize(in: png)
            } catch {
                throw readOnlyProtocolFailure(reason: "screenshot_png_header_invalid")
            }
            guard pngPixelSize == expectedPixelSize else {
                throw readOnlyProtocolFailure(reason: "screenshot_pixel_size_mismatch")
            }

            let geometry: ScreenGeometry
            do {
                geometry = try ScreenGeometry(
                    viewportInScreenPoints: runnerGeometry.viewportInScreenPoints,
                    pixelSize: pngPixelSize,
                    scale: runnerGeometry.scale,
                    devicePhysicalOrientation: runnerGeometry.devicePhysicalOrientation,
                    display: runnerGeometry.display,
                    cornerRadii: runnerGeometry.cornerRadii
                )
            } catch {
                throw readOnlyProtocolFailure(reason: "screenshot_geometry_incoherent")
            }

            let digest = SHA256.hash(data: png)
                .map { String(format: "%02x", $0) }
                .joined()
            do {
                return try PlatformScreenshot(
                    png: png,
                    geometry: geometry,
                    sha256: digest
                )
            } catch {
                throw readOnlyProtocolFailure(reason: "screenshot_platform_contract_rejected")
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TrailError {
            throw error
        } catch let error as AndroidScreenshotCommandExecutionError {
            throw mapCommandError(error)
        } catch {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Android screenshot capture could not be executed.",
                retryable: true,
                details: [.init(key: "operation", value: "android-screenshot")],
                causes: [.internal]
            )
        }
    }

    /// How the Emulator's host capture shows this screen. The host draws the device as it is
    /// held, so it shows the interface only when the hold is the one the interface's turn stands
    /// for (`landscapeLeft` ⇔ `ROTATION_90`), on a single panel and on either panel of a
    /// foldable alike (measured on `pixel_fold`: the inner panel reads 0 held in portrait and 3
    /// held landscape-left; the cover keeps portrait held sideways). A geometry without a display
    /// (no turn reported) keeps the host as before: what it captures stays checked against it.
    /// The held orientation is read from the accelerometer on the device's own axes, so a device
    /// whose natural orientation is landscape (a tablet) reads `portrait` held that way, at
    /// `ROTATION_0`.
    package enum HostView: Equatable {
        case interface
        /// The interface is turned from the hold: the host would show it sideways or upside down.
        case turned
        /// The hold is unknown: only a capture on its side can tell.
        case holdUnknown
    }

    package static func hostView(_ geometry: ScreenGeometry) -> HostView {
        guard let display = geometry.display else { return .interface }
        let heldTurns: Int
        switch geometry.devicePhysicalOrientation {
        case .portrait: heldTurns = 0
        case .landscapeRight: heldTurns = 1
        case .portraitUpsideDown: heldTurns = 2
        case .landscapeLeft: heldTurns = 3
        case .faceUp, .faceDown, .unknown, nil: return .holdUnknown
        }
        return heldTurns == ((display.contentRotation % 4) + 4) % 4 ? .interface : .turned
    }

    /// Whether `png` is the expected screen a quarter turn off (width and height swapped).
    private func isTransposed(_ png: Data, expected: ScreenPixelSize) throws -> Bool {
        guard expected.width != expected.height else { return false }
        let size: ScreenPixelSize
        do {
            size = try PNGHeader.pixelSize(in: png)
        } catch {
            throw readOnlyProtocolFailure(reason: "screenshot_png_header_invalid")
        }
        return size.width == expected.height && size.height == expected.width
    }

    /// The gRPC host frame, or nil to continue with the console bridge: no reachable endpoint, an
    /// inactive display, or a transport that failed before answering. A deadline or cancellation
    /// ends the capture; the bytes are validated by the caller like any host PNG.
    private func captureHostFrame(
        _ hostFrameCapture: (any AndroidHostFrameCapturing)?,
        serial: String,
        timeoutNanoseconds: UInt64
    ) async throws -> Data? {
        guard let hostFrameCapture else { return nil }
        do {
            guard let png = try await hostFrameCapture.png(
                serial: serial,
                timeoutNanoseconds: timeoutNanoseconds
            ) else {
                debugLog("android_screenshot_host_frame_unavailable", ["reason": "no_endpoint_or_frame"])
                return nil
            }
            return png
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TrailError where error.code == .timeout {
            throw error
        } catch {
            debugLog(
                "android_screenshot_host_frame_unavailable",
                [
                    "reason": "transport_failed",
                    "code": (error as? TrailError).map { $0.code.rawValue } ?? "unknown",
                    "causeType": String(reflecting: type(of: error)),
                ]
            )
            return nil
        }
    }

    private func captureHostPNG(
        executor: any AndroidScreenshotCommandExecuting,
        adbPath: String,
        serial: String,
        timeoutNanoseconds: UInt64
    ) async throws -> Data {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-android-screenshot-\(UUID().uuidString.lowercased())")
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Android host screenshot storage could not be prepared.",
                retryable: true,
                details: [.init(key: "operation", value: "android-screenshot-host")],
                causes: [.internal]
            )
        }
        defer { removeTemporaryDirectory(directory) }

        let command = AndroidScreenshotCommand(
            executable: adbPath,
            arguments: [
                "-s", serial,
                "emu", "screenrecord", "screenshot",
                "--display", "0",
                directory.path,
            ],
            standardOutputLimitBytes: AndroidScreenshotCaptureLimits.maximumStandardErrorBytes,
            standardErrorLimitBytes: AndroidScreenshotCaptureLimits.maximumStandardErrorBytes
        )

        let result: AndroidScreenshotCommandResult
        do {
            result = try await executor.run(command, timeoutNanoseconds: timeoutNanoseconds)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AndroidScreenshotCommandExecutionError {
            switch error {
            case .subprocessFailed:
                throw HostUnavailable(reason: "subprocess_unavailable", termination: nil)
            case .timedOut:
                throw mapCommandError(error, source: "host")
            case .invalidOutputLimit:
                throw mapCommandError(error, source: "host")
            case .outputLimitExceeded:
                throw readOnlyProtocolFailure(reason: "host_command_output_exceeded_limit")
            }
        }
        try Task.checkCancellation()

        guard !result.standardOutputTruncated, !result.standardErrorTruncated else {
            throw readOnlyProtocolFailure(reason: "host_command_diagnostics_truncated")
        }
        guard result.standardOutput.count <= command.standardOutputLimitBytes,
              result.standardError.count <= command.standardErrorLimitBytes
        else {
            throw readOnlyProtocolFailure(reason: "host_command_diagnostics_exceeded_limit")
        }
        guard result.termination.succeeded else {
            throw HostUnavailable(
                reason: "command_unavailable",
                termination: result.termination.diagnosticValue
            )
        }

        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [
                    .fileSizeKey,
                    .isRegularFileKey,
                    .isSymbolicLinkKey,
                ],
                options: []
            )
        } catch {
            throw readOnlyProtocolFailure(reason: "host_output_directory_unreadable")
        }
        guard files.count == 1,
              let screenshotURL = files.first,
              screenshotURL.pathExtension.lowercased() == "png"
        else {
            throw readOnlyProtocolFailure(reason: "host_output_file_set_invalid")
        }

        let values: URLResourceValues
        do {
            values = try screenshotURL.resourceValues(forKeys: [
                .fileSizeKey,
                .isRegularFileKey,
                .isSymbolicLinkKey,
            ])
        } catch {
            throw readOnlyProtocolFailure(reason: "host_output_metadata_unreadable")
        }
        guard values.isRegularFile == true,
              values.isSymbolicLink != true,
              let fileSize = values.fileSize,
              fileSize > 0,
              fileSize <= ScreenOutputLimits.maximumScreenshotBytes
        else {
            throw readOnlyProtocolFailure(reason: "host_output_file_invalid")
        }

        let png: Data
        do {
            png = try Data(contentsOf: screenshotURL, options: [.mappedIfSafe])
        } catch {
            throw readOnlyProtocolFailure(reason: "host_output_file_unreadable")
        }
        guard png.count == fileSize,
              png.count <= ScreenOutputLimits.maximumScreenshotBytes
        else {
            throw readOnlyProtocolFailure(reason: "host_output_file_changed")
        }
        return png
    }

    private func captureLogicalPNG(
        adbPath: String,
        serial: String,
        timeoutNanoseconds: UInt64,
        forceDefaultDisplay: Bool = false
    ) async throws -> Data {
        let deadline = Self.addingClamped(timeoutNanoseconds, to: clock.now())
        if !forceDefaultDisplay {
            let png = try await runLogicalCapture(
                adbPath: adbPath,
                arguments: ["-s", serial, "exec-out", "screencap", "-p"],
                timeoutNanoseconds: timeoutNanoseconds
            )
            // With more than one display (a Pixel Fold's two panels) `screencap` without `-d`
            // writes this notice to stdout ahead of the PNG. Capture the default display by its
            // physical id.
            guard png.starts(with: Self.multipleDisplaysNotice) else { return png }
        }
        let displayID = try await defaultDisplayPhysicalID(
            adbPath: adbPath,
            serial: serial,
            timeoutNanoseconds: try remainingNanoseconds(until: deadline)
        )
        debugLog("android_screenshot_logical_multiple_displays", ["displayID": displayID])
        return try await runLogicalCapture(
            adbPath: adbPath,
            arguments: ["-s", serial, "exec-out", "screencap", "-d", displayID, "-p"],
            timeoutNanoseconds: try remainingNanoseconds(until: deadline)
        )
    }

    private static let multipleDisplaysNotice = Data("[Warning] Multiple displays".utf8)

    private func runLogicalCapture(
        adbPath: String,
        arguments: [String],
        timeoutNanoseconds: UInt64
    ) async throws -> Data {
        let command = AndroidScreenshotCommand(
            executable: adbPath,
            arguments: arguments,
            standardOutputLimitBytes: ScreenOutputLimits.maximumScreenshotBytes,
            standardErrorLimitBytes: AndroidScreenshotCaptureLimits.maximumStandardErrorBytes
        )
        return try await runBounded(command, timeoutNanoseconds: timeoutNanoseconds)
    }

    /// The physical id (`local:<id>`) of the device that drives logical display 0, which is the lit
    /// panel on a foldable. `screencap -d` takes this id, not the logical one.
    private func defaultDisplayPhysicalID(
        adbPath: String,
        serial: String,
        timeoutNanoseconds: UInt64
    ) async throws -> String {
        let command = AndroidScreenshotCommand(
            executable: adbPath,
            arguments: ["-s", serial, "exec-out", "dumpsys", "display"],
            standardOutputLimitBytes: 4 * 1_024 * 1_024,
            standardErrorLimitBytes: AndroidScreenshotCaptureLimits.maximumStandardErrorBytes
        )
        let output = try await runBounded(command, timeoutNanoseconds: timeoutNanoseconds)
        guard let displayID = Self.defaultDisplayPhysicalID(
            fromDumpsysDisplay: String(decoding: output, as: UTF8.self)
        ) else {
            throw readOnlyProtocolFailure(reason: "default_display_physical_id_unresolved")
        }
        return displayID
    }

    /// `dumpsys display` lists each logical display as `  Display <n>:` followed by its fields;
    /// `mPrimaryDisplayDevice=<name>(local:<id>)` names the physical device behind it.
    package static func defaultDisplayPhysicalID(fromDumpsysDisplay output: String) -> String? {
        var inDefaultDisplay = false
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Display "), line.hasSuffix(":") {
                inDefaultDisplay = line == "Display 0:"
                continue
            }
            guard inDefaultDisplay, line.hasPrefix("mPrimaryDisplayDevice="),
                  let marker = line.range(of: "(local:", options: .backwards)
            else { continue }
            let digits = line[marker.upperBound...].prefix(while: \.isNumber)
            return digits.isEmpty ? nil : String(digits)
        }
        return nil
    }

    private func runBounded(
        _ command: AndroidScreenshotCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> Data {
        let result = try await fallbackExecutor.run(
            command,
            timeoutNanoseconds: timeoutNanoseconds
        )
        try Task.checkCancellation()
        guard !result.standardOutputTruncated,
              result.standardOutput.count <= command.standardOutputLimitBytes
        else {
            throw readOnlyProtocolFailure(reason: "screenshot_stdout_exceeded_limit")
        }
        guard !result.standardErrorTruncated,
              result.standardError.count <= command.standardErrorLimitBytes
        else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Android screenshot diagnostics exceeded their bounded capture.",
                retryable: true,
                details: [.init(key: "operation", value: "android-screenshot")]
            )
        }
        guard result.termination.succeeded else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "ADB screenshot capture did not exit successfully.",
                retryable: true,
                details: [
                    .init(key: "operation", value: "android-screenshot"),
                    .init(key: "termination", value: result.termination.diagnosticValue),
                ]
            )
        }
        return result.standardOutput
    }

    private func remainingNanoseconds(until deadline: UInt64) throws -> UInt64 {
        let now = clock.now()
        guard deadline > now else {
            throw TrailError(
                code: .timeout,
                message: "Android screenshot capture exceeded its deadline.",
                retryable: true,
                details: [.init(key: "operation", value: "android-screenshot")]
            )
        }
        return deadline - now
    }

    private static func addingClamped(_ duration: UInt64, to start: UInt64) -> UInt64 {
        let (deadline, overflow) = start.addingReportingOverflow(duration)
        return overflow ? UInt64.max : deadline
    }

    private func removeTemporaryDirectory(_ directory: URL) {
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            debugLog(
                "android_screenshot_temporary_cleanup_failed",
                ["causeType": String(reflecting: type(of: error))]
            )
        }
    }

    private func readOnlyProtocolFailure(reason: String) -> TrailError {
        TrailError(
            code: .protocolMismatch,
            message: "Android screenshot bytes are incoherent with the active screen geometry.",
            retryable: true,
            details: [
                .init(key: "operation", value: "android-screenshot"),
                .init(key: "reason", value: reason),
            ]
        )
    }

    private func mapCommandError(
        _ error: AndroidScreenshotCommandExecutionError,
        source: String = "adb"
    ) -> TrailError {
        switch error {
        case .invalidOutputLimit:
            TrailError(
                code: .internal,
                message: "Android screenshot capture was configured with an invalid output limit.",
                causes: [.internal]
            )
        case .timedOut:
            TrailError(
                code: .timeout,
                message: "Android screenshot capture exceeded its deadline.",
                retryable: true,
                details: [.init(key: "operation", value: "android-screenshot")]
            )
        case .outputLimitExceeded:
            readOnlyProtocolFailure(reason: "screenshot_output_exceeded_limit")
        case .subprocessFailed:
            TrailError(
                code: .hostTransportUnavailable,
                message: source == "host"
                    ? "Android host screenshot capture could not be started."
                    : "ADB screenshot capture could not be started.",
                retryable: true,
                details: [.init(key: "operation", value: "android-screenshot")]
            )
        }
    }

    package static func defaultDebugLog(_ event: String, _ context: [String: String]) {
        let fields = context
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: " ")
        AndroidLog.screenshot.debug("\(event, privacy: .private) \(fields, privacy: .private)")
    }
}
