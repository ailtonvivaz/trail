import Foundation
import TrailRuntime
import TrailTools

/// One `.ips` crash report, as read.
public struct IOSCrashReport: Hashable, Sendable {
    /// The Simulator the process ran in, from `coalitionName`. Nil for a host process and for
    /// every report of a physical device (no coalition of a Simulator).
    public let simulatorUDID: String?
    public let report: CrashSystemReport

    public init(simulatorUDID: String?, report: CrashSystemReport) {
        self.simulatorUDID = simulatorUDID
        self.report = report
    }
}

/// Reads an iOS `.ips` (the host's ReportCrash for a Simulator process, or the one the device itself
/// writes for a physical iPhone; the format is the same and the coalition is optional): line 1 is a JSON header,
/// the rest one JSON payload (measured on iOS 26.2/27.2, fixtures in
/// `Tests/Fixtures/CrashReports/ios-simulator/`). Fields are copied as written; the only reading
/// is which kind of crash the explicit fields say it was.
public struct IOSCrashReportParser: Sendable {
    public init() {}

    /// `bug_type` of a process crash. Other types (jetsam, stackshot, analytics) are not crashes of
    /// one process and are skipped by the caller.
    public static let crashBugTypes: Set<String> = ["309"]
    public static let coalitionPrefix = "com.apple.CoreSimulator.SimDevice."
    public static let fileExtension = "ips"

    public enum Failure: Error, Hashable, Sendable {
        case notAReport
        case notACrash(bugType: String?)
        case missingField(String)
    }

    /// `path` is where the system wrote the report; it names the source and is the file the
    /// collection copies.
    public func parse(_ data: Data, path: URL, capturedAt: Date) throws -> IOSCrashReport {
        guard let newline = data.firstIndex(of: 0x0A) else { throw Failure.notAReport }
        let decoder = JSONDecoder()
        let header: Header
        let payload: Payload
        do {
            header = try decoder.decode(Header.self, from: data[data.startIndex..<newline])
            payload = try decoder.decode(Payload.self, from: data[data.index(after: newline)...])
        } catch {
            throw Failure.notAReport
        }
        guard let bugType = header.bugType ?? payload.bugType, Self.crashBugTypes.contains(bugType) else {
            throw Failure.notACrash(bugType: header.bugType ?? payload.bugType)
        }
        guard let incident = header.incidentID ?? payload.incident else {
            throw Failure.missingField("incident_id")
        }
        guard let occurredAt = payload.captureTime.flatMap({ Self.date($0) }) ?? header.timestamp.flatMap({ Self.date($0) }) else {
            throw Failure.missingField("captureTime")
        }

        let images = payload.usedImages ?? []
        let threads = payload.threads ?? []
        let crashedThread: CrashThread? = payload.faultingThread.flatMap { index in
            guard threads.indices.contains(index) else { return nil }
            let thread = threads[index]
            return CrashThread(
                index: index,
                name: thread.name,
                queue: thread.queue,
                frames: Self.frames(thread.frames ?? [], images: images)
            )
        }
        let exceptionFrames = payload.lastExceptionBacktrace.map { Self.frames($0, images: images) }

        let exception = CrashException(
            type: payload.exception?.type,
            signal: payload.exception?.signal,
            subtype: payload.exception?.subtype,
            codes: payload.exception?.codes,
            termination: payload.termination?.indicator
        )
        let kind: CrashKind = if let exceptionFrames, !exceptionFrames.isEmpty {
            .objcException
        } else if exception.signal != nil || exception.type != nil {
            .signal
        } else {
            .unknown
        }

        let applicationID = payload.bundleInfo?.identifier ?? header.bundleID
        let processName = payload.procName ?? header.name ?? applicationID ?? "?"
        let isSystem = header.isFirstParty == 1 || applicationID == nil

        let report = CrashSystemReport(
            systemReportID: incident,
            pid: payload.pid,
            processName: processName,
            applicationID: applicationID,
            processRole: isSystem ? .system : .application,
            occurredAt: occurredAt,
            kind: kind,
            exception: exception,
            crashedThread: crashedThread,
            exceptionFrames: exceptionFrames,
            application: CrashApplicationInfo(
                version: payload.bundleInfo?.shortVersion ?? header.appVersion,
                build: payload.bundleInfo?.version ?? header.buildVersion
            ),
            source: CrashSource(kind: .systemReport, reference: path.path, capturedAt: capturedAt),
            attachment: .file(path)
        )
        return IOSCrashReport(
            simulatorUDID: payload.coalitionName.flatMap { Self.simulatorUDID(fromCoalition: $0) },
            report: report
        )
    }

    public static func simulatorUDID(fromCoalition name: String) -> String? {
        guard name.hasPrefix(coalitionPrefix) else { return nil }
        let udid = String(name.dropFirst(coalitionPrefix.count))
        return udid.isEmpty ? nil : udid
    }

    static func frames(_ frames: [Frame], images: [Image]) -> [CrashFrame] {
        frames.enumerated().map { index, frame in
            let image = frame.imageIndex.flatMap { images.indices.contains($0) ? images[$0].name : nil }
            return CrashFrame(
                index: index,
                image: image,
                symbol: frame.symbol,
                symbolOffset: frame.symbolLocation,
                imageOffset: frame.imageOffset,
                file: frame.sourceFile,
                line: frame.sourceLine
            )
        }
    }

    /// `2026-11-07 13:45:38.5749 -0300`: date, time with any number of fraction digits, offset.
    public static func date(_ text: String) -> Date? {
        let parts = text.split(separator: " ")
        guard parts.count == 3 else { return nil }
        let day = parts[0].split(separator: "-").compactMap { Int($0) }
        let clock = parts[1].split(separator: ":")
        guard day.count == 3, clock.count == 3,
              let hour = Int(clock[0]), let minute = Int(clock[1])
        else { return nil }
        // A report is untrusted input: check every index, never trap.
        let secondParts = clock[2].split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let secondText = secondParts.first, let second = Int(secondText),
              (1970...9999).contains(day[0]), (1...12).contains(day[1]), (1...31).contains(day[2]),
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
        let offset = parts[2]
        guard offset.count == 5, let sign = offset.first, sign == "+" || sign == "-",
              let hours = Int(offset.dropFirst().prefix(2)), let minutes = Int(offset.suffix(2))
        else { return nil }
        let offsetSeconds = (hours * 3_600 + minutes * 60) * (sign == "-" ? -1 : 1)
        guard let zone = TimeZone(secondsFromGMT: offsetSeconds) else { return nil }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let components = DateComponents(
            year: day[0], month: day[1], day: day[2],
            hour: hour, minute: minute, second: second
        )
        guard let whole = calendar.date(from: components) else { return nil }
        return whole.addingTimeInterval(fraction)
    }

    struct Header: Decodable {
        let bugType: String?
        let incidentID: String?
        let bundleID: String?
        let name: String?
        let appVersion: String?
        let buildVersion: String?
        let isFirstParty: Int?
        let timestamp: String?

        private enum CodingKeys: String, CodingKey {
            case bugType = "bug_type"
            case incidentID = "incident_id"
            case bundleID
            case name
            case appVersion = "app_version"
            case buildVersion = "build_version"
            case isFirstParty = "is_first_party"
            case timestamp
        }
    }

    struct Payload: Decodable {
        struct BundleInfo: Decodable {
            let identifier: String?
            let shortVersion: String?
            let version: String?

            private enum CodingKeys: String, CodingKey {
                case identifier = "CFBundleIdentifier"
                case shortVersion = "CFBundleShortVersionString"
                case version = "CFBundleVersion"
            }
        }

        struct Exception: Decodable {
            let type: String?
            let signal: String?
            let subtype: String?
            let codes: String?
        }

        struct Termination: Decodable {
            let indicator: String?
        }

        struct Thread: Decodable {
            let name: String?
            let queue: String?
            let frames: [Frame]?
        }

        let bugType: String?
        let incident: String?
        let pid: Int32?
        let procName: String?
        let coalitionName: String?
        let captureTime: String?
        let bundleInfo: BundleInfo?
        let exception: Exception?
        let termination: Termination?
        let faultingThread: Int?
        let threads: [Thread]?
        let lastExceptionBacktrace: [Frame]?
        let usedImages: [Image]?

        private enum CodingKeys: String, CodingKey {
            case bugType = "bug_type"
            case incident, pid, procName, coalitionName, captureTime, bundleInfo, exception
            case termination, faultingThread, threads, lastExceptionBacktrace, usedImages
        }
    }

    struct Frame: Decodable {
        let imageIndex: Int?
        let imageOffset: UInt64?
        let symbol: String?
        let symbolLocation: Int?
        let sourceFile: String?
        let sourceLine: Int?
    }

    struct Image: Decodable {
        let name: String?
    }
}
