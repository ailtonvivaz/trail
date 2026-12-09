import Foundation
import TrailIOSShared
import TrailLogging
import TrailTools

enum IOSCrashCaptureLog {
    static let logger = TrailLogger(.ios, "crashes")
}

/// The host folders where ReportCrash writes Simulator crash reports (measured: never the device's
/// own `CrashReporter` folder), and the reading of them by device.
struct IOSDiagnosticReportsScanner: Sendable {
    let directories: [URL]

    static var defaultDirectories: [URL] {
        let reports = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        return [reports, reports.appendingPathComponent("Retired", isDirectory: true)]
    }

    init(directories: [URL] = IOSDiagnosticReportsScanner.defaultDirectories) {
        self.directories = directories
    }

    /// Every `.ips` file in the folders, by file name (a report moved to `Retired/` keeps its name).
    func reportFiles() -> [String: URL] {
        var files: [String: URL] = [:]
        for directory in directories {
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            } catch {
                IOSCrashCaptureLog.logger.debug(
                    "Crash report folder unreadable",
                    ["folder": .private(directory.path), "error.type": .type(of: error)]
                )
                continue
            }
            for name in names where name.hasSuffix(".\(IOSCrashReportParser.fileExtension)") {
                files[name] = files[name] ?? directory.appendingPathComponent(name)
            }
        }
        return files
    }

    /// The crash reports of the Simulator `udid`, oldest first. A file that names another device
    /// is skipped before it is decoded; one that does not decode is logged and skipped.
    func reports(udid: String, files: [URL]? = nil, capturedAt: Date = Date()) -> [CrashSystemReport] {
        let marker = Data((IOSCrashReportParser.coalitionPrefix + udid).utf8)
        let candidates = files ?? Array(reportFiles().values)
        return candidates.compactMap { file -> CrashSystemReport? in
            read(file, udid: udid, marker: marker, capturedAt: capturedAt)
        }
        .sorted { $0.occurredAt < $1.occurredAt }
    }

    /// One report of `udid`, or nil (another device, not a crash, unreadable — each logged).
    func read(_ file: URL, udid: String, capturedAt: Date) -> CrashSystemReport? {
        read(file, udid: udid, marker: Data((IOSCrashReportParser.coalitionPrefix + udid).utf8), capturedAt: capturedAt)
    }

    private func read(_ file: URL, udid: String, marker: Data, capturedAt: Date) -> CrashSystemReport? {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch {
            IOSCrashCaptureLog.logger.debug(
                "Crash report unreadable",
                ["file": .private(file.lastPathComponent), "error.type": .type(of: error)]
            )
            return nil
        }
        guard data.range(of: marker) != nil else { return nil }
        do {
            let parsed = try IOSCrashReportParser().parse(data, path: file, capturedAt: capturedAt)
            guard parsed.simulatorUDID == udid else { return nil }
            return parsed.report
        } catch {
            IOSCrashCaptureLog.logger.debug(
                "Crash report skipped",
                ["file": .private(file.lastPathComponent), "reason": .error(error)]
            )
            return nil
        }
    }
}
