import Foundation
import TrailTools

/// Turns the device's crash-related log lines into crash evidence. Lines come from
/// one `logcat -v threadtime -b crash -b main -b system` stream filtered to the tags below and
/// parsed by `AndroidLogBackfillParser`.
///
/// `FATAL EXCEPTION` and debuggerd's report span many lines, all with the same logger pid and tag;
/// a block ends when another line arrives or the caller flushes (the stream went quiet).
struct AndroidCrashLogReader: Sendable {
    static let runtimeTag = "AndroidRuntime"
    static let debuggerdTag = "DEBUG"
    static let libcTag = "libc"
    static let activityManagerTag = "ActivityManager"
    /// `-s` filter for logcat: only these tags at these levels leave the device.
    static let logcatFilter = ["AndroidRuntime:E", "libc:F", "DEBUG:F", "ActivityManager:I"]

    private struct Block: Sendable {
        let tag: String
        let loggerPID: Int?
        var entries: [LogEntry]
    }

    private var open: Block?

    init() {}

    /// Trail's own Android helper (Runner, accessibility/camera helpers): the Runtime force-stops
    /// and restarts it by itself, so its deaths are never the user's crashes.
    static let trailHelperPrefix = "app.vivaz.trail."

    static func isTrailHelper(_ evidence: CrashEvidence) -> Bool {
        let name: String? = switch evidence {
        case let .processStarted(start): start.applicationID ?? start.processName
        case let .processEnded(exit), let .processExited(exit): exit.applicationID ?? exit.processName
        case let .logSignal(signal): signal.applicationID ?? signal.processName
        case let .systemReport(report, _): report.applicationID ?? report.processName
        }
        return name?.hasPrefix(trailHelperPrefix) == true
    }

    mutating func read(_ entry: LogEntry, at date: Date) -> [CrashEvidence] {
        readAll(entry, at: date).filter { !Self.isTrailHelper($0) }
    }

    private mutating func readAll(_ entry: LogEntry, at date: Date) -> [CrashEvidence] {
        if var block = open, continues(block, with: entry) {
            block.entries.append(entry)
            open = block
            return []
        }
        var evidence = flush(at: date)
        switch entry.tag ?? "" {
        case Self.runtimeTag where entry.message.hasPrefix("FATAL EXCEPTION"):
            open = Block(tag: Self.runtimeTag, loggerPID: entry.processID, entries: [entry])
        case Self.debuggerdTag where entry.message.contains("*** *** ***"):
            open = Block(tag: Self.debuggerdTag, loggerPID: entry.processID, entries: [entry])
        case Self.libcTag where entry.message.hasPrefix("Fatal signal"):
            if let signal = Self.fatalSignal(entry, at: date) { evidence.append(.logSignal(signal)) }
        case Self.activityManagerTag:
            if let exit = Self.processDied(entry, at: date) {
                evidence.append(.processExited(exit))
            } else if let start = Self.processStarted(entry, at: date) {
                evidence.append(.processStarted(start))
            }
        default:
            break
        }
        return evidence
    }

    /// Closes the block in progress, if any.
    mutating func flush(at date: Date) -> [CrashEvidence] {
        flushAll(at: date).filter { !Self.isTrailHelper($0) }
    }

    private mutating func flushAll(at date: Date) -> [CrashEvidence] {
        guard let block = open else { return [] }
        open = nil
        let signal: CrashLogSignal? = switch block.tag {
        case Self.runtimeTag: Self.javaException(block.entries, at: date)
        case Self.debuggerdTag: Self.debuggerdReport(block.entries, at: date)
        default: nil
        }
        return signal.map { [.logSignal($0)] } ?? []
    }

    private func continues(_ block: Block, with entry: LogEntry) -> Bool {
        // A continuation line without the threadtime prefix belongs to the block in progress.
        guard let tag = entry.tag else { return true }
        guard tag == block.tag, entry.processID == block.loggerPID else { return false }
        switch tag {
        case Self.runtimeTag: return !entry.message.hasPrefix("FATAL EXCEPTION")
        case Self.debuggerdTag: return !entry.message.contains("*** *** ***")
        default: return false
        }
    }

    private static func raw(_ entries: [LogEntry]) -> String {
        entries.map(\.raw).joined(separator: "\n")
    }

    /// `FATAL EXCEPTION: <thread>`, `Process: <pkg>, PID: <n>`, the exception line, `at …` frames.
    static func javaException(_ entries: [LogEntry], at date: Date) -> CrashLogSignal? {
        let lines = entries.map(\.message)
        guard let first = lines.first else { return nil }
        let thread = AndroidCrashText.value(of: "FATAL EXCEPTION", in: first)
        var processName: String?
        var pid = entries.first?.processID.flatMap { Int32(exactly: $0) }
        var exceptionLine: String?
        var frames: [CrashFrame] = []
        var inCause = false
        for line in lines.dropFirst() {
            if let process = AndroidCrashText.value(of: "Process", in: line) {
                let parts = process.components(separatedBy: ", PID: ")
                processName = parts.first
                if parts.count == 2, let value = Int32(parts[1].trimmingCharacters(in: .whitespaces)) { pid = value }
                continue
            }
            if line.hasPrefix("Caused by:") { inCause = true; continue }
            if let frame = AndroidCrashText.javaFrame(line, index: frames.count) {
                if !inCause { frames.append(frame) }
                continue
            }
            if exceptionLine == nil, !line.trimmingCharacters(in: .whitespaces).isEmpty, !inCause {
                exceptionLine = line
            }
        }
        let type = exceptionLine.flatMap { AndroidCrashText.exceptionType($0) }
        let isJavaScript = AndroidCrashText.isJavaScriptFatal(exceptionType: type)
        return CrashLogSignal(
            pid: pid,
            applicationID: AndroidCrashText.package(ofProcess: processName),
            processName: processName,
            at: date,
            kind: isJavaScript ? .jsFatal : .javaException,
            message: exceptionLine,
            exception: CrashException(type: type),
            frames: frames,
            threadName: thread,
            // `JavascriptException`'s message ends in `, stack:` and the JS frames, one a line.
            javascriptFrames: isJavaScript
                ? CrashLogSignalReader.javascriptFrames(in: lines.dropFirst().joined(separator: "\n"))
                : nil,
            // `FATAL EXCEPTION` is the uncaught-exception handler: the process ends after it,
            // though only once a "keeps stopping" dialog is gone.
            isFatal: pid != nil,
            source: CrashSource(
                kind: .crashBuffer,
                reference: pid.map { "pid \($0)" },
                excerpt: raw(entries),
                capturedAt: date
            )
        )
    }

    /// debuggerd's block: the crashed process (`pid: …  >>> pkg <<<`), signal, abort message,
    /// cause and backtrace. The logger pid is crash_dump's, not the app's.
    static func debuggerdReport(_ entries: [LogEntry], at date: Date) -> CrashLogSignal? {
        let native = AndroidNativeCrashText(lines: entries.map(\.message))
        guard let pid = native.pid else { return nil }
        return CrashLogSignal(
            pid: pid,
            applicationID: AndroidCrashText.package(ofProcess: native.process),
            processName: native.process,
            at: date,
            kind: .nativeSignal,
            message: native.abortMessage,
            exception: native.exception,
            frames: native.frames,
            source: CrashSource(kind: .crashBuffer, reference: "pid \(pid)", excerpt: raw(entries), capturedAt: date)
        )
    }

    /// `Fatal signal 11 (SIGSEGV), code 1 (SEGV_MAPERR), … in tid N (name), pid N (name)`: libc
    /// writes it from the dying process itself, before debuggerd.
    static func fatalSignal(_ entry: LogEntry, at date: Date) -> CrashLogSignal? {
        let text = entry.message
        var pid = entry.processID.flatMap { Int32(exactly: $0) }
        var name: String?
        if let marker = text.range(of: ", pid ", options: .backwards) {
            let rest = text[marker.upperBound...]
            if let value = Int32(rest.prefix(while: { $0.isNumber })) { pid = value }
            if let open = rest.firstIndex(of: "("), let close = rest[open...].firstIndex(of: ")") {
                name = String(rest[rest.index(after: open)..<close])
            }
        }
        guard let pid else { return nil }
        let signal = AndroidCrashText.signal(text)
        return CrashLogSignal(
            pid: pid,
            processName: name,
            at: date,
            kind: .nativeSignal,
            exception: CrashException(signal: signal?.signal, subtype: signal?.code),
            source: CrashSource(kind: .processLog, reference: "pid \(pid)", excerpt: entry.raw, capturedAt: date)
        )
    }

    /// `Start proc 4321:com.x/u0a190 for next-top-activity {…}`.
    static func processStarted(_ entry: LogEntry, at date: Date) -> CrashProcessStart? {
        let text = entry.message
        guard text.hasPrefix("Start proc ") else { return nil }
        let rest = text.dropFirst("Start proc ".count)
        let digits = rest.prefix(while: { $0.isNumber })
        guard let pid = Int32(digits) else { return nil }
        let afterPID = rest.dropFirst(digits.count)
        guard afterPID.first == ":" else { return nil }
        let name = String(afterPID.dropFirst().prefix(while: { $0 != "/" && $0 != " " }))
        guard !name.isEmpty else { return nil }
        return CrashProcessStart(pid: pid, applicationID: AndroidCrashText.package(ofProcess: name), processName: name, at: date)
    }

    /// `ANR in com.x (com.x/.MainActivity)`: the system declared an ANR of that process. Not
    /// evidence by itself (the process lives on); the report is dropbox's `data_app_anr`.
    static func anrDeclaredProcess(_ entry: LogEntry) -> String? {
        guard entry.tag == activityManagerTag, entry.message.hasPrefix("ANR in ") else { return nil }
        let name = entry.message.dropFirst("ANR in ".count).prefix { $0 != " " }
        guard !name.isEmpty, !name.hasPrefix(trailHelperPrefix) else { return nil }
        return String(name)
    }

    /// `Process com.x (pid 4321) has died: fg  TOP`.
    static func processDied(_ entry: LogEntry, at date: Date) -> CrashProcessExit? {
        let text = entry.message
        // Untrusted text: the marker is searched only after the name starts, so the slice below
        // is always well-formed.
        guard text.hasPrefix("Process "), text.contains(") has died") else { return nil }
        let nameStart = text.index(text.startIndex, offsetBy: "Process ".count)
        guard let pidMarker = text.range(of: " (pid ", range: nameStart..<text.endIndex) else { return nil }
        let name = String(text[nameStart..<pidMarker.lowerBound])
        guard let pid = Int32(text[pidMarker.upperBound...].prefix(while: { $0.isNumber })), !name.isEmpty else { return nil }
        return CrashProcessExit(
            pid: pid,
            applicationID: AndroidCrashText.package(ofProcess: name),
            processName: name,
            at: date,
            source: CrashSource(kind: .processExit, reference: "pid \(pid)", excerpt: entry.raw, capturedAt: date)
        )
    }
}

/// What a debuggerd report says, wherever it is printed (crash buffer, dropbox, tombstone).
struct AndroidNativeCrashText: Sendable {
    let pid: Int32?
    let process: String?
    let exception: CrashException
    let abortMessage: String?
    let frames: [CrashFrame]

    init(lines: [String]) {
        var pid: Int32?
        var process: String?
        var signal: (signal: String, code: String?)?
        var cause: String?
        var abort: String?
        var cmdline: String?
        var frames: [CrashFrame] = []
        var inBacktrace = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if pid == nil, let found = AndroidCrashText.debuggerdProcess(trimmed) {
                pid = found.pid
                process = found.process
            } else if signal == nil, trimmed.hasPrefix("signal ") {
                signal = AndroidCrashText.signal(trimmed)
            } else if let value = AndroidCrashText.value(of: "Cause", in: trimmed) {
                cause = value
            } else if let message = AndroidCrashText.abortMessage(trimmed) {
                abort = message
            } else if let value = AndroidCrashText.value(of: "Cmdline", in: trimmed) {
                cmdline = value
            } else if trimmed == "backtrace:" {
                inBacktrace = true
            } else if inBacktrace {
                if let frame = AndroidCrashText.nativeFrame(trimmed) {
                    frames.append(frame)
                } else if !trimmed.isEmpty {
                    inBacktrace = false
                }
            }
        }
        self.pid = pid
        self.process = process ?? cmdline
        exception = CrashException(signal: signal?.signal, subtype: signal?.code, termination: cause)
        abortMessage = abort
        self.frames = frames
    }
}
