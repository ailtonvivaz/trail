import Foundation
import TrailRuntime

/// The default display's geometry read over ADB, for a Session whose Runner cannot start yet (a
/// locked device). It is the same geometry the Runner reports (`displayGeometry` in
/// `AndroidRunnerOutputService.kt`): `Display.getRealMetrics` pixels, already turned with the
/// display, in logical points of `densityDpi / 160` — minus the accelerometer reading the Runner
/// adds as the physical orientation.
///
/// The primary read is the logical display's `DisplayInfo` in `dumpsys display`
/// (`real W x H` is what `getRealMetrics` returns, `density D` its `densityDpi`), stable since
/// Android 4.2. When that line cannot be parsed, `wm size` and `wm density` give the natural
/// (portrait) geometry, honouring overrides.
package struct AndroidDisplayGeometryReader: Sendable {
    let adbPath: String
    let serial: String
    let commandExecutor: any AndroidCommandExecuting
    let timeoutNanoseconds: UInt64

    package init(
        adbPath: String,
        serial: String,
        commandExecutor: any AndroidCommandExecuting,
        timeoutNanoseconds: UInt64
    ) {
        self.adbPath = adbPath
        self.serial = serial
        self.commandExecutor = commandExecutor
        self.timeoutNanoseconds = timeoutNanoseconds
    }

    package func read() async throws -> ScreenGeometry {
        let display = try await shell(["dumpsys", "display"], outputLimitBytes: 4 * 1_024 * 1_024)
        if let geometry = try Self.geometry(fromDumpsysDisplay: display) {
            return geometry
        }
        Self.debugLog(
            "android_display_geometry_dumpsys_unparsed serial=\(serial) bytes=\(display.utf8.count)"
        )
        let size = try await shell(["wm", "size"], outputLimitBytes: 16 * 1_024)
        let density = try await shell(["wm", "density"], outputLimitBytes: 16 * 1_024)
        guard let geometry = try Self.geometry(wmSize: size, wmDensity: density) else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The Android display geometry could not be read over ADB.",
                retryable: true,
                details: [.init(key: "operation", value: "android-display-geometry")]
            )
        }
        return geometry
    }

    /// The default display's geometry from `dumpsys display`, or nil when no `DisplayInfo` of
    /// display 0 states its real size and density. The window manager's override (rotation
    /// applied) wins over the base info.
    static func geometry(fromDumpsysDisplay output: String) throws -> ScreenGeometry? {
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
        let candidates = lines.filter { $0.contains("DisplayInfo{") && isDefaultDisplay($0) }
        let preferred = candidates.first { $0.contains("mOverrideDisplayInfo=") }
            ?? candidates.first
        guard let line = preferred,
              let real = firstMatch(#"real (\d+) x (\d+)"#, in: line),
              let width = Int(real[0]), let height = Int(real[1]),
              let densityMatch = firstMatch(#"density (\d+) \("#, in: line),
              let densityDpi = Int(densityMatch[0]),
              let geometry = try geometry(pixelWidth: width, pixelHeight: height, densityDpi: densityDpi)
        else { return nil }
        // The corners follow the display's current rotation, like the real size does: they are
        // already in the upright (interface) picture.
        let upright = try geometry.withCornerRadii(cornerRadii(inDisplayInfo: line))
        // The interface's turn, as the Runner reports it (`surfaceRotation`).
        guard let rotation = rotation(inDisplayInfo: line) else { return upright }
        return try AndroidSingleDisplay.geometry(upright, surfaceRotation: rotation)
    }

    /// The official rounded-corner radii of `roundedCorners RoundedCorners{[RoundedCorner{position=
    /// TopLeft, radius=95, center=...}, ...]}` (pixels), or nil when the display states none, a
    /// corner is missing or every radius is zero (a square display).
    static func cornerRadii(inDisplayInfo line: String) -> ScreenCornerRadii? {
        guard let start = line.range(of: "roundedCorners RoundedCorners{") else { return nil }
        let tail = String(line[start.upperBound...])
        guard let expression = try? NSRegularExpression(
            pattern: #"RoundedCorner\{position=(\w+), radius=(\d+)"#
        ) else { return nil }
        var radii: [String: Double] = [:]
        for match in expression.matches(in: tail, range: NSRange(tail.startIndex..., in: tail)) {
            guard let name = Range(match.range(at: 1), in: tail),
                  let value = Range(match.range(at: 2), in: tail),
                  let radius = Double(tail[value])
            else { continue }
            radii[String(tail[name])] = radius
        }
        guard let topLeft = radii["TopLeft"], let topRight = radii["TopRight"],
              let bottomRight = radii["BottomRight"], let bottomLeft = radii["BottomLeft"]
        else { return nil }
        do {
            let parsed = try ScreenCornerRadii(
                topLeft: topLeft, topRight: topRight, bottomRight: bottomRight, bottomLeft: bottomLeft
            )
            return parsed.isZero ? nil : parsed
        } catch {
            debugLog("android_display_corner_radii_invalid error=\(error)")
            return nil
        }
    }

    /// The default display's `Surface.ROTATION_*` (0...3), the interface rotation the guest draws
    /// with. The screen stream needs it: the Emulator's host frame follows only the PHYSICAL
    /// rotation, so an interface turned on a device held still arrives lying on its side.
    package func readSurfaceRotation() async throws -> Int {
        let display = try await shell(["dumpsys", "display"], outputLimitBytes: 4 * 1_024 * 1_024)
        guard let rotation = Self.surfaceRotation(fromDumpsysDisplay: display) else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The Android display rotation could not be read over ADB.",
                retryable: true,
                details: [.init(key: "operation", value: "android-display-rotation")]
            )
        }
        return rotation
    }

    /// The upright geometry and the interface rotation from one `dumpsys display`, for input that
    /// addresses the native panel (the Emulator's touch injection).
    package func readWithRotation() async throws -> (geometry: ScreenGeometry, surfaceRotation: Int) {
        let display = try await shell(["dumpsys", "display"], outputLimitBytes: 4 * 1_024 * 1_024)
        guard let geometry = try Self.geometry(fromDumpsysDisplay: display),
              let rotation = Self.surfaceRotation(fromDumpsysDisplay: display)
        else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The Android display geometry could not be read over ADB.",
                retryable: true,
                details: [.init(key: "operation", value: "android-display-geometry-rotation")]
            )
        }
        return (geometry, rotation)
    }

    /// `rotation N` of the same `DisplayInfo` line the geometry comes from.
    package static func surfaceRotation(fromDumpsysDisplay output: String) -> Int? {
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
        let candidates = lines.filter { $0.contains("DisplayInfo{") && isDefaultDisplay($0) }
        let preferred = candidates.first { $0.contains("mOverrideDisplayInfo=") }
            ?? candidates.first
        guard let line = preferred else { return nil }
        return rotation(inDisplayInfo: line)
    }

    private static func rotation(inDisplayInfo line: String) -> Int? {
        guard let match = firstMatch(#", rotation (\d+)"#, in: line),
              let rotation = Int(match[0]), (0 ... 3).contains(rotation)
        else { return nil }
        return rotation
    }

    /// The natural geometry from `wm size` and `wm density`; an override wins over the physical
    /// value, as it does for the display.
    static func geometry(wmSize: String, wmDensity: String) throws -> ScreenGeometry? {
        let size = firstMatch(#"Override size: (\d+)x(\d+)"#, in: wmSize)
            ?? firstMatch(#"Physical size: (\d+)x(\d+)"#, in: wmSize)
        let density = firstMatch(#"Override density: (\d+)"#, in: wmDensity)
            ?? firstMatch(#"Physical density: (\d+)"#, in: wmDensity)
        guard let size, let width = Int(size[0]), let height = Int(size[1]),
              let density, let densityDpi = Int(density[0])
        else { return nil }
        return try geometry(pixelWidth: width, pixelHeight: height, densityDpi: densityDpi)
    }

    /// The Runner's conversion: points are pixels over `densityDpi / 160`.
    static func geometry(pixelWidth: Int, pixelHeight: Int, densityDpi: Int) throws -> ScreenGeometry? {
        guard pixelWidth > 0, pixelHeight > 0, densityDpi > 0 else { return nil }
        let scale = Double(densityDpi) / 160
        return try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0,
                y: 0,
                width: Double(pixelWidth) / scale,
                height: Double(pixelHeight) / scale
            ),
            pixelSize: ScreenPixelSize(width: pixelWidth, height: pixelHeight),
            scale: scale
        )
    }

    private static func isDefaultDisplay(_ line: String) -> Bool {
        firstMatch(#"displayId (\d+)"#, in: line)?.first == "0"
    }

    private static func firstMatch(_ pattern: String, in text: String) -> [String]? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(
                  in: text,
                  range: NSRange(text.startIndex..., in: text)
              ),
              match.numberOfRanges > 1
        else { return nil }
        return (1 ..< match.numberOfRanges).compactMap { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) }
        }
    }

    private func shell(_ arguments: [String], outputLimitBytes: Int) async throws -> String {
        let result = try await commandExecutor.run(
            AndroidCommand(
                executable: adbPath,
                arguments: ["-s", serial, "shell"] + arguments,
                outputLimitBytes: outputLimitBytes
            ),
            timeoutNanoseconds: timeoutNanoseconds
        )
        guard result.termination.succeeded else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android display geometry read failed over ADB.",
                retryable: true,
                details: [.init(key: "operation", value: arguments.joined(separator: " "))]
            )
        }
        return result.standardOutput
    }

    private static func debugLog(_ message: String) {
        AndroidLog.display.debug("\(message, privacy: .private)")
    }
}
