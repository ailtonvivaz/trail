import Foundation
import Synchronization

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Trail's own log file: `<data folder>/logs/<process>.log`, or `<process>.dev.log` for a process
/// that reveals private values (`TrailLog.revealsPrivateValues`).
///
/// It takes every level, so what happened on a user's machine can be read after the fact; the
/// platform log starts at `notice` and forgets. It is bounded: when the file passes
/// `maximumBytes` it becomes `<process>.log.1` (replacing the previous one) and a new file starts,
/// so a process never holds more than twice the limit.
///
/// Several processes may write the same file (every `trail` invocation writes `cli.log`). Each
/// line is one `write` on a descriptor opened for appending, which the system keeps whole, and
/// rotation happens under an exclusive lock on a file beside the log.
///
/// A logger must never take its process down: a failure to open or write is reported once on
/// standard error and the line is dropped.
public final class TrailFileLogSink: TrailLogSink {
    public static let defaultMaximumBytes: Int64 = 20 * 1_024 * 1_024

    public let fileURL: URL
    public var rotatedFileURL: URL { Self.rotatedURL(of: fileURL) }

    private let process: String
    private let processID: Int32
    private let maximumBytes: Int64
    private let state: Mutex<State>

    private struct State {
        var descriptor: Int32 = -1
        /// The file's size as this process last knew it: its size when opened plus what this
        /// process wrote. Another writer makes it an underestimate, which `recheckInterval` bounds.
        var knownBytes: Int64 = 0
        var bytesSinceCheck: Int64 = 0
        /// Rotation failed (a `.1` this user cannot remove): the file keeps growing and rotation is
        /// tried again only at the next recheck, not on every line.
        var rotationBlocked = false
        var reportedFailure = false
    }

    /// How much this process writes before it looks at the file itself again, to notice that
    /// another process rotated it or filled it.
    private static let recheckInterval: Int64 = 256 * 1_024

    /// The log file of `process` (`daemon`, `desktop`, `cli`, `mcp`) under `logsDirectory`.
    /// `revealing` names the file of a process that writes private values as they are, so a
    /// release diagnostics archive can leave it out by its name alone.
    public convenience init(
        logsDirectory: URL,
        process: String,
        revealing: Bool = false,
        maximumBytes: Int64 = TrailFileLogSink.defaultMaximumBytes
    ) {
        self.init(
            fileURL: logsDirectory
                .appendingPathComponent(Self.fileName(process: process, revealing: revealing), isDirectory: false),
            process: process,
            maximumBytes: maximumBytes
        )
    }

    /// `<process>.log`, or `<process>.dev.log` when the process reveals private values.
    public static func fileName(process: String, revealing: Bool) -> String {
        revealing ? "\(process).dev.log" : "\(process).log"
    }

    /// Whether a file of the log folder was written by a process that reveals private values:
    /// `<process>.dev.log` or its rotated `<process>.dev.log.1`.
    public static func isRevealing(fileName: String) -> Bool {
        fileName.hasSuffix(".dev.log") || fileName.hasSuffix(".dev.log.1")
    }

    public init(fileURL: URL, process: String, maximumBytes: Int64 = TrailFileLogSink.defaultMaximumBytes) {
        self.fileURL = fileURL
        self.process = process
        self.maximumBytes = max(maximumBytes, 1)
        processID = ProcessInfo.processInfo.processIdentifier
        state = Mutex(State())
    }

    deinit {
        let descriptor = state.withLock { $0.descriptor }
        Self.closeFile(descriptor)
    }

    public static func rotatedURL(of fileURL: URL) -> URL {
        fileURL.appendingPathExtension("1")
    }

    public func write(_ entry: TrailLogEntry) {
        let bytes = Array(TrailLogLine.format(entry, process: process, processID: processID).utf8)
        state.withLock { state in
            guard open(&state) else { return }
            if (!state.rotationBlocked && state.knownBytes + Int64(bytes.count) > maximumBytes)
                || state.bytesSinceCheck >= Self.recheckInterval
            {
                rotateIfNeeded(&state, incoming: Int64(bytes.count))
                guard open(&state) else { return }
            }
            guard Self.writeAll(bytes, to: state.descriptor) else {
                report("write", &state)
                Self.closeFile(state.descriptor)
                state.descriptor = -1
                return
            }
            state.knownBytes += Int64(bytes.count)
            state.bytesSinceCheck += Int64(bytes.count)
        }
    }

    // MARK: - File

    private func open(_ state: inout State) -> Bool {
        if state.descriptor >= 0 { return true }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            report("create the folder of", &state)
            return false
        }
        let descriptor = Self.openForAppending(fileURL.path)
        guard descriptor >= 0 else {
            report("open", &state)
            return false
        }
        state.descriptor = descriptor
        state.knownBytes = Self.size(of: descriptor) ?? 0
        state.bytesSinceCheck = 0
        return true
    }

    /// Re-reads the file's real state and rotates when the line would not fit. Runs under the
    /// rotation lock, so two processes at the limit rotate once, not twice.
    private func rotateIfNeeded(_ state: inout State, incoming: Int64) {
        let lock = Self.openForAppending(fileURL.path + ".lock")
        defer { Self.unlockAndClose(lock) }
        if lock >= 0 { Self.lockExclusively(lock) }

        // Another process may have rotated: this descriptor then points at the `.1` file.
        if !Self.isSameFile(descriptor: state.descriptor, path: fileURL.path) {
            Self.closeFile(state.descriptor)
            state.descriptor = -1
            guard open(&state) else { return }
        } else {
            state.knownBytes = Self.size(of: state.descriptor) ?? state.knownBytes
            state.bytesSinceCheck = 0
        }
        guard state.knownBytes + incoming > maximumBytes, state.knownBytes > 0 else { return }

        Self.closeFile(state.descriptor)
        state.descriptor = -1
        do {
            let rotated = rotatedFileURL
            if FileManager.default.fileExists(atPath: rotated.path) {
                try FileManager.default.removeItem(at: rotated)
            }
            try FileManager.default.moveItem(at: fileURL, to: rotated)
            state.rotationBlocked = false
        } catch {
            state.rotationBlocked = true
            report("rotate", &state)
        }
    }

    private func report(_ action: String, _ state: inout State) {
        guard !state.reportedFailure else { return }
        state.reportedFailure = true
        FileHandle.standardError.write(
            Data("trail: could not \(action) the log file at \(fileURL.path); some lines may be missing from it.\n".utf8)
        )
    }

    // MARK: - Platform

    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
    private static func openForAppending(_ path: String) -> Int32 {
        // 0600: a log can name devices and paths of this user; nobody else reads it.
        systemOpen(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
    }

    private static func closeFile(_ descriptor: Int32) {
        guard descriptor >= 0 else { return }
        _ = close(descriptor)
    }

    private static func writeAll(_ bytes: [UInt8], to descriptor: Int32) -> Bool {
        bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = systemWrite(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
            }
            return true
        }
    }

    private static func size(of descriptor: Int32) -> Int64? {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return nil }
        return Int64(info.st_size)
    }

    private static func isSameFile(descriptor: Int32, path: String) -> Bool {
        var held = stat()
        var named = stat()
        guard fstat(descriptor, &held) == 0, stat(path, &named) == 0 else { return false }
        return held.st_ino == named.st_ino && held.st_dev == named.st_dev
    }

    private static func lockExclusively(_ descriptor: Int32) {
        while flock(descriptor, LOCK_EX) != 0, errno == EINTR {}
    }

    private static func unlockAndClose(_ descriptor: Int32) {
        guard descriptor >= 0 else { return }
        _ = flock(descriptor, LOCK_UN)
        _ = close(descriptor)
    }
    #else
    // No POSIX descriptors (Windows): one writer per file is assumed, through Foundation.
    private static let handles = Mutex<[Int32: FileHandle]>([:])
    private static let nextHandle = Atomic<Int32>(1)

    private static func openForAppending(_ path: String) -> Int32 {
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        guard let handle = FileHandle(forWritingAtPath: path),
              (try? handle.seekToEnd()) != nil
        else { return -1 }
        let identifier = nextHandle.add(1, ordering: .relaxed).oldValue
        handles.withLock { $0[identifier] = handle }
        return identifier
    }

    private static func closeFile(_ descriptor: Int32) {
        guard descriptor >= 0 else { return }
        let handle = handles.withLock { $0.removeValue(forKey: descriptor) }
        try? handle?.close()
    }

    private static func writeAll(_ bytes: [UInt8], to descriptor: Int32) -> Bool {
        guard let handle = handles.withLock({ $0[descriptor] }) else { return false }
        return (try? handle.write(contentsOf: Data(bytes))) != nil
    }

    private static func size(of descriptor: Int32) -> Int64? {
        guard let handle = handles.withLock({ $0[descriptor] }),
              let offset = try? handle.offset()
        else { return nil }
        return Int64(offset)
    }

    private static func isSameFile(descriptor: Int32, path: String) -> Bool { true }
    private static func lockExclusively(_ descriptor: Int32) {}
    private static func unlockAndClose(_ descriptor: Int32) { closeFile(descriptor) }
    #endif
}

#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
// The sink has methods named `open` and `write`; inside it those names hide the system calls.
private func systemOpen(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 {
    open(path, flags, mode)
}

private func systemWrite(_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
    write(descriptor, bytes, count)
}
#endif
