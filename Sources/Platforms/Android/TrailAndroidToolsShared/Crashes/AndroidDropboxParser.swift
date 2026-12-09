import Foundation
import TrailLogging
import TrailTools

enum AndroidCrashCaptureLog {
    static let logger = TrailLogger(.android, "crashes")
}

/// Reads `dumpsys dropbox --print <tags…>`: the system's stored crash reports, readable as shell
/// without root (measured on the Android 16 Emulator).
///
/// Each entry: a `====` separator, `YYYY-MM-DD HH:MM:SS[.mmm] <tag> (text, N bytes)`, `Key: value`
/// headers (none for a tombstone), a blank line and the body as the system wrote it.
struct AndroidDropboxParser: Sendable {
    static let separator = "========================================"
    /// Only to recognize a header while splitting; dates are read again with the device's zone.
    static let utc = TimeZone(secondsFromGMT: 0)!

    /// Crash tags Trail reads, with the kind each one is.
    static let tags: [String: CrashKind] = [
        "data_app_crash": .javaException,
        "system_app_crash": .javaException,
        "system_server_crash": .javaException,
        "data_app_native_crash": .nativeSignal,
        "system_app_native_crash": .nativeSignal,
        "SYSTEM_TOMBSTONE": .nativeSignal,
        "data_app_anr": .anr,
        "system_app_anr": .anr,
    ]

    /// One shell line that prints, per crash entry, `TAG <tag>` and then that entry's own dump as
    /// one unwrapped base64 line: every entry of the crash tags, or one day's (`YYYY-MM-DD`,
    /// device-local).
    ///
    /// Each entry is printed alone because a dump's first entry is the only one whose start is
    /// proven when the entries are compressed (ANRs are): their byte count is the compressed size,
    /// so a later entry in a shared dump can only be kept unattributed. The listing (`dumpsys
    /// dropbox <tag> [day]`, no `--print`) gives each entry's `YYYY-MM-DD HH:MM:SS`, and dropbox
    /// ANDs its search arguments (each must equal the tag or be part of the entry's date), so
    /// `--print <tag> "<date> <time>"` prints that entry. A forged listing line can only name a
    /// time: what prints for it is still dropbox's own entry, or nothing.
    /// A body can never forge the framing (base64 has no newline), and a dump cut at the output
    /// limit loses only its last entries.
    static func dumpScript(day: String?) -> String {
        let dayArgument = day.map { " \($0)" } ?? ""
        let tags = Self.tags.keys.sorted().joined(separator: " ")
        let stamp = "^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} $t "
        return "for t in \(tags); do dumpsys dropbox $t\(dayArgument) | grep -E \"\(stamp)\" | cut -d\" \" -f1,2 | uniq"
            + " | while read d h; do echo \"TAG $t\"; dumpsys dropbox --print $t \"$d $h\" | base64 -w 0; echo; done; done"
    }

    /// `dumpScript`'s output → each tag's raw dump. A line that does not decode (cut at the limit)
    /// is skipped with a debug log.
    static func tagDumps(_ output: String) -> [(tag: String, dump: Data)] {
        var result: [(tag: String, dump: Data)] = []
        var pendingTag: String?
        for raw in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("TAG ") {
                let tag = String(line.dropFirst(4))
                pendingTag = Self.tags[tag] == nil ? nil : tag
                continue
            }
            guard let tag = pendingTag else { continue }
            pendingTag = nil
            guard !line.isEmpty else { continue }
            guard let dump = Data(base64Encoded: line) else {
                AndroidCrashCaptureLog.logger.debug("Dropbox dump did not decode (cut at the limit?)", ["tag": .private(tag)])
                continue
            }
            result.append((tag, dump))
        }
        return result
    }

    /// `date`'s day as dropbox prints it in `timeZone` (the device's).
    static func day(_ date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// One entry as split from the dump.
    struct Entry: Hashable, Sendable {
        var lines: [String]
        /// Whether its start is proven: it is the first entry, or the entry before it had a printed
        /// byte count and every one of those bytes was consumed before this separator. An entry
        /// split off by a header alone may be text the previous entry's body carried, so it is
        /// recorded raw and attributed to nothing.
        let isAttributable: Bool
    }

    /// `timeZone` is the device's: entry times are printed in its local time without an offset.
    /// `output` is the dump's raw bytes, so byte counts are checked against what the device sent.
    /// `tag`: the dump holds only this tag's entries, so a header of any other tag is body text.
    func parse(_ output: Data, tag: String? = nil, timeZone: TimeZone, capturedAt: Date) -> [CrashSystemReport] {
        Self.entries(in: output, tag: tag).compactMap { entry in
            parse(entry: entry, timeZone: timeZone, capturedAt: capturedAt)
        }
    }

    func parse(_ output: String, timeZone: TimeZone, capturedAt: Date) -> [CrashSystemReport] {
        parse(Data(output.utf8), timeZone: timeZone, capturedAt: capturedAt)
    }

    /// Splits the dump into entries. A body is untrusted text and may itself contain the
    /// separator and a header:
    /// - in a plain text entry (`(text, N bytes)`), lines belong to the body until its N raw bytes
    ///   are consumed, and only then can a separator start the next entry (proven when that entry
    ///   was proven; an unproven entry's count proves nothing);
    /// - in an entry without a usable count (compressed), a separator starts the next entry only
    ///   when a well-formed header of a crash tag follows, timed no earlier than the current one;
    ///   that next entry is unproven (`isAttributable` false).
    static func entries(in output: Data, tag onlyTag: String? = nil) -> [Entry] {
        let lines = rawLines(output)
        var entries: [Entry] = []
        var current: [String]?
        var currentAttributable = true
        var currentHeader: Header?
        /// Raw body bytes of the current entry still to come; nil when the count is unknown.
        var remaining: Int?
        var expectingHeader = false
        for (index, line) in lines.enumerated() {
            if line.text == separator, index + 1 < lines.count,
               let next = header(lines[index + 1].text, timeZone: Self.utc),
               onlyTag == nil || next.tag == onlyTag
            {
                let boundary: Bool?
                if current == nil {
                    boundary = true
                } else if let left = remaining {
                    // A count only proves the next start if the entry that printed it was proven
                    // itself: an unproven entry's header may be forged along with its count.
                    boundary = left <= 0 ? currentAttributable : nil
                } else if Self.tags[next.tag] != nil, next.date >= (currentHeader?.date ?? .distantPast) {
                    boundary = false
                } else {
                    boundary = nil
                }
                if let proven = boundary {
                    if let current { entries.append(Entry(lines: current, isAttributable: currentAttributable)) }
                    current = []
                    currentAttributable = proven
                    currentHeader = nil
                    remaining = nil
                    expectingHeader = true
                    continue
                }
            }
            guard current != nil else { continue }
            current?.append(line.text)
            if expectingHeader {
                expectingHeader = false
                currentHeader = header(line.text, timeZone: Self.utc)
                remaining = currentHeader?.byteCount
            } else if let left = remaining {
                remaining = left - (line.byteCount + 1)
            }
        }
        if let current { entries.append(Entry(lines: current, isAttributable: currentAttributable)) }
        return entries
    }

    struct RawLine: Hashable, Sendable {
        /// The line decoded strictly as UTF-8; invalid bytes become U+FFFD only here, never in the count.
        let text: String
        /// The line's raw length in bytes, without its newline.
        let byteCount: Int
    }

    /// Lines of the raw dump, split on `\n`; a trailing `\r` is dropped from the text (and kept in
    /// the count, since it was sent).
    static func rawLines(_ data: Data) -> [RawLine] {
        var lines: [RawLine] = []
        var start = data.startIndex
        func emit(_ end: Data.Index) {
            let bytes = data[start..<end]
            var text = String(data: bytes, encoding: .utf8) ?? String(decoding: bytes, as: UTF8.self)
            if text.hasSuffix("\r") { text.removeLast() }
            lines.append(RawLine(text: text, byteCount: bytes.count))
        }
        for index in data.indices where data[index] == 0x0A {
            emit(index)
            start = data.index(after: index)
        }
        emit(data.endIndex)
        return lines
    }

    private func parse(entry: Entry, timeZone: TimeZone, capturedAt: Date) -> CrashSystemReport? {
        let lines = entry.lines
        guard let headerIndex = lines.firstIndex(where: { !$0.isEmpty }),
              let header = Self.header(lines[headerIndex], timeZone: timeZone),
              let tagKind = Self.tags[header.tag]
        else { return nil }
        guard header.isText else {
            AndroidCrashCaptureLog.logger.debug("Dropbox entry skipped: not text", ["tag": .private(header.tag)])
            return nil
        }

        var fields: [String: String] = [:]
        var bodyStart = headerIndex + 1
        while bodyStart < lines.count {
            let line = lines[bodyStart]
            if line.isEmpty { bodyStart += 1; break }
            guard !line.hasPrefix("*** "), let colon = line.range(of: ": ") else { break }
            fields[String(line[..<colon.lowerBound])] = String(line[colon.upperBound...])
            bodyStart += 1
        }
        let body = Array(lines[min(bodyStart, lines.count)...])
        let text = lines[headerIndex...].joined(separator: "\n")

        guard entry.isAttributable else {
            // Its start is not proven: it may be text the previous entry carried. Kept raw, read
            // for nothing — no app, no pid, no kind — so it never joins or names a crash.
            guard let milliseconds = Self.epochMilliseconds(header.date) else { return nil }
            let id = Self.systemReportID(tag: header.tag, milliseconds: milliseconds, text: text)
            AndroidCrashCaptureLog.logger.debug("Dropbox entry kept unattributed", ["tag": .private(header.tag)])
            // Never stands for a user app: kept with the system role, out of the app's list, its
            // actions and its pill (it may be text another entry carried).
            return CrashSystemReport(
                systemReportID: id,
                pid: nil,
                processName: header.tag,
                applicationID: nil,
                processRole: .system,
                occurredAt: header.date,
                kind: .unknown,
                source: CrashSource(kind: .dropbox, reference: id, excerpt: text, capturedAt: capturedAt, systemReportID: id),
                attachment: .contents(name: "dropbox-\(header.tag)-\(milliseconds)-unattributed.txt", data: Data(text.utf8))
            )
        }

        let packageInfo = fields["Package"].map { Self.packageField($0) }
        var applicationID = packageInfo?.id ?? AndroidCrashText.package(ofProcess: fields["Process"])
        var pid = fields["PID"].flatMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
        var kind = tagKind
        var message: String?
        var exception: CrashException?
        var thread: CrashThread?
        var nativeProcess: String?

        switch tagKind {
        case .nativeSignal:
            let native = AndroidNativeCrashText(lines: body)
            if pid == nil { pid = native.pid }
            nativeProcess = native.process
            if applicationID == nil { applicationID = AndroidCrashText.package(ofProcess: native.process) }
            message = native.abortMessage
            exception = native.exception
            thread = native.frames.isEmpty ? nil : CrashThread(frames: native.frames)
        case .anr:
            message = fields["Subject"] ?? Self.anrSubject(body)
            thread = Self.anrMainThread(body)
        default:
            let java = Self.javaBody(body)
            message = java.exceptionLine
            let type = java.exceptionLine.flatMap { AndroidCrashText.exceptionType($0) }
            exception = CrashException(type: type)
            if AndroidCrashText.isJavaScriptFatal(exceptionType: type) { kind = .jsFatal }
            thread = java.frames.isEmpty ? nil : CrashThread(frames: java.frames)
        }

        let processName = fields["Process"] ?? nativeProcess ?? applicationID ?? header.tag
        let role: CrashProcessRole = if header.tag.hasPrefix("system_") {
            .system
        } else if header.tag == "SYSTEM_TOMBSTONE" {
            // A tombstone names its process; a system daemon is a path (`/system/bin/…`).
            (applicationID ?? "/").hasPrefix("/") ? .system : .application
        } else {
            .application
        }
        guard let milliseconds = Self.epochMilliseconds(header.date) else { return nil }
        let id = Self.systemReportID(tag: header.tag, milliseconds: milliseconds, text: text)

        return CrashSystemReport(
            systemReportID: id,
            pid: pid,
            processName: processName,
            applicationID: role == .system && header.tag == "SYSTEM_TOMBSTONE" ? nil : applicationID,
            processRole: role,
            occurredAt: header.date,
            kind: kind,
            exception: exception,
            message: message,
            crashedThread: thread,
            application: packageInfo.map { CrashApplicationInfo(version: $0.version, build: $0.build) },
            osVersion: nil,
            source: CrashSource(
                kind: header.tag == "SYSTEM_TOMBSTONE" ? .tombstone : .dropbox,
                reference: id,
                excerpt: text,
                capturedAt: capturedAt,
                systemReportID: id
            ),
            attachment: .contents(name: "dropbox-\(header.tag)-\(milliseconds).txt", data: Data(text.utf8))
        )
    }

    struct Header: Hashable, Sendable {
        let date: Date
        let tag: String
        let isText: Bool
        /// The printed length of a plain text entry; nil for compressed or unreadable counts.
        var byteCount: Int?
    }

    /// `2026-11-07 14:00:31 data_app_crash (text, 1210 bytes)`; the time may carry milliseconds.
    static func header(_ line: String, timeZone: TimeZone) -> Header? {
        let tokens = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
        guard tokens.count >= 3 else { return nil }
        let day = tokens[0].split(separator: "-").compactMap { Int($0) }
        let clock = tokens[1].split(separator: ":")
        guard day.count == 3, clock.count == 3, let hour = Int(clock[0]), let minute = Int(clock[1]) else {
            return nil
        }
        // Device output is untrusted: every index is checked, nothing traps.
        let secondParts = clock[2].split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let secondText = secondParts.first, let second = Int(secondText),
              Self.plausibleYears.contains(day[0]), (1...12).contains(day[1]), (1...31).contains(day[2]),
              (0...23).contains(hour), (0...59).contains(minute), (0...60).contains(second)
        else { return nil }
        var fraction = 0.0
        if secondParts.count == 2 {
            // Digits only: `Double` would also take `1e5` and skew the time by hours.
            let digits = secondParts[1]
            guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Double("0." + digits)
            else { return nil }
            fraction = value
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let whole = calendar.date(from: DateComponents(
            year: day[0], month: day[1], day: day[2], hour: hour, minute: minute, second: second
        )) else { return nil }
        let rest = tokens.count == 4 ? String(tokens[3]) : ""
        return Header(
            date: whole.addingTimeInterval(fraction),
            tag: String(tokens[2]),
            isText: rest.hasPrefix("(text") || rest.hasPrefix("(compressed text"),
            byteCount: rest.hasPrefix("(text, ") ? Self.byteCount(rest) : nil
        )
    }

    /// Years a real entry can carry; anything else is not a header (and would overflow ids).
    static let plausibleYears = 1970...9999

    /// `(text, 1210 bytes)` → 1210. Only a plain text entry's count is its printed length; a
    /// compressed entry's is not.
    static func byteCount(_ text: String) -> Int? {
        guard text.hasSuffix(" bytes)") else { return nil }
        let inner = text.dropFirst("(text, ".count).dropLast(" bytes)".count)
        guard let value = Int(inner), value >= 0 else { return nil }
        return value
    }

    /// `<tag>@<epoch-ms>#<hash>`: the same entry gets the same id in every dump (full or by day,
    /// proven or not), so dedup never makes it twice. FNV-1a 64 of the entry's text.
    static func systemReportID(tag: String, milliseconds: Int64, text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01b3
        }
        return "\(tag)@\(milliseconds)#" + String(hash, radix: 16)
    }

    /// Milliseconds since 1970, or nil when the date cannot be one (never traps).
    static func epochMilliseconds(_ date: Date) -> Int64? {
        let value = (date.timeIntervalSince1970 * 1_000).rounded()
        guard value.isFinite else { return nil }
        return Int64(exactly: value)
    }

    /// `com.x v12 (1.2.0)` → id, build `12`, version `1.2.0`.
    static func packageField(_ value: String) -> (id: String, build: String?, version: String?) {
        let tokens = value.split(separator: " ", maxSplits: 2)
        let id = tokens.first.map(String.init) ?? value
        var build: String?
        if tokens.count > 1, tokens[1].hasPrefix("v") { build = String(tokens[1].dropFirst()) }
        var version: String?
        if tokens.count > 2, tokens[2].hasPrefix("("), tokens[2].hasSuffix(")") {
            version = String(tokens[2].dropFirst().dropLast())
        }
        return (id, build, version)
    }

    /// The exception line and its own frames; a `Caused by:` chain stays in the raw text.
    static func javaBody(_ body: [String]) -> (exceptionLine: String?, frames: [CrashFrame]) {
        var exceptionLine: String?
        var frames: [CrashFrame] = []
        for line in body {
            if line.hasPrefix("Caused by:") { break }
            if let frame = AndroidCrashText.javaFrame(line, index: frames.count) {
                frames.append(frame)
            } else if exceptionLine == nil, !line.trimmingCharacters(in: .whitespaces).isEmpty {
                exceptionLine = line
            }
        }
        return (exceptionLine, frames)
    }

    /// An ANR's `Subject:` when the system printed it in the body, after the pressure and CPU
    /// blocks (Android 16 does): searched only before the first thread dump (`----- pid N at …`),
    /// so a stack's text never stands for it.
    static func anrSubject(_ body: [String]) -> String? {
        for line in body {
            if line.hasPrefix("----- pid ") { return nil }
            if let subject = AndroidCrashText.value(of: "Subject", in: line), !subject.isEmpty { return subject }
        }
        return nil
    }

    /// An ANR's `"main"` thread stack, as the trace printed it.
    static func anrMainThread(_ body: [String]) -> CrashThread? {
        guard let start = body.firstIndex(where: { $0.hasPrefix("\"main\"") }) else { return nil }
        var frames: [CrashFrame] = []
        for line in body[body.index(after: start)...] {
            if line.trimmingCharacters(in: .whitespaces).isEmpty { break }
            if let frame = AndroidCrashText.javaFrame(line, index: frames.count) { frames.append(frame) }
        }
        return frames.isEmpty ? nil : CrashThread(name: "main", frames: frames)
    }
}
