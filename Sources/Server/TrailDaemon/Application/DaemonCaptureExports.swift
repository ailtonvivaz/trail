import Foundation
import Synchronization
import TrailRuntime
import TrailTools

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct DaemonCaptureExportStatus: Codable, Sendable, Hashable {
    enum Phase: String, Codable, Sendable {
        case rendering, completed, failed, interrupted, unavailable
    }

    let exportID: String
    var phase: Phase
    let startedAt: Date
    var progress: Int?
    var result: DaemonCaptureExport?
}

/// The renderer can report every frame. Reads always see its furthest point, but the gallery
/// refreshes at most once a second per render, plus the start and end of the attempt.
final class DaemonCaptureExportJob: Sendable {
    let captureID: String
    let source: URL
    let exportID: String
    let folder: URL
    private let changes: ChangeSignal<Int>
    private struct State {
        var percentage: Int?
        var notified: ContinuousClock.Instant?
    }
    private let state = Mutex(State())

    init(capture: DaemonCaptureStatus, exportID: String, folder: URL, changes: ChangeSignal<Int>) {
        self.captureID = capture.manifest.id
        self.source = capture.directory
        self.exportID = exportID
        self.folder = folder
        self.changes = changes
    }

    var progress: Int? { state.withLock { $0.percentage } }

    func report(_ fraction: Double) {
        guard fraction.isFinite else { return }
        let percentage = min(99, Int(min(1, max(0, fraction)) * 100))
        let notify = state.withLock { state in
            guard percentage > (state.percentage ?? -1) else { return false }
            state.percentage = percentage
            let now = ContinuousClock.now
            if let last = state.notified, now - last < .seconds(1) { return false }
            state.notified = now
            return true
        }
        if notify { changes.notifyAll() }
    }
}

/// Mutated synchronously on the daemon actor. Only this process knows which renders are
/// running. A receipt without a terminal update after a restart is therefore interrupted,
/// even when the writer left a playable file.
struct DaemonCaptureExports: Sendable {
    static let recentLimit = 8
    static let duplicate = TrailError(
        code: .invalidArgument, message: "This export ID has already been used for this capture."
    )
    private static let logger = TrailLogger(.daemon, "capture-exports")

    private struct Receipt: Codable {
        let package: String
        let source: Identity?
        let kind: DaemonCaptureKind?
        let capturedAt: Date?
        let reservation: Identity?
        var output: Identity?
        var status: DaemonCaptureExportStatus
    }

    /// A package can gain a preview or a new title while a render runs. Its directory must
    /// stay the same, whereas the exported file must also retain the exact revision we wrote.
    private struct Identity: Codable, Equatable {
        let volume: UInt64
        let inode: UInt64
        let created: Date?
        let modified: Date?
        let changeSeconds: Int64?
        let changeNanoseconds: Int64?

        init?(at url: URL, byteCount: UInt64? = nil) {
            guard url.isFileURL else { return nil }
            #if canImport(Darwin) || canImport(Glibc)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return nil }
            volume = UInt64(truncatingIfNeeded: info.st_dev)
            inode = UInt64(info.st_ino)
            #if canImport(Darwin)
            let birth = info.st_birthtimespec
            created = Date(timeIntervalSince1970: Double(birth.tv_sec) + Double(birth.tv_nsec) / 1e9)
            let changed = info.st_ctimespec
            #else
            created = nil
            let changed = info.st_ctim
            #endif
            if let byteCount {
                guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                      UInt64(exactly: info.st_size) == byteCount else { return nil }
                changeSeconds = Int64(changed.tv_sec)
                changeNanoseconds = Int64(changed.tv_nsec)
            } else {
                guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { return nil }
                changeSeconds = nil
                changeNanoseconds = nil
            }
            modified = nil
            #else
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                guard let device = attributes[.systemNumber] as? NSNumber,
                      let number = attributes[.systemFileNumber] as? NSNumber else { return nil }
                volume = device.uint64Value
                inode = number.uint64Value
                created = attributes[.creationDate] as? Date
                if let byteCount {
                    guard attributes[.type] as? FileAttributeType == .typeRegular,
                          (attributes[.size] as? NSNumber)?.uint64Value == byteCount,
                          let date = attributes[.modificationDate] as? Date else { return nil }
                    modified = date
                } else {
                    guard attributes[.type] as? FileAttributeType == .typeDirectory else { return nil }
                    modified = nil
                }
                changeSeconds = nil
                changeNanoseconds = nil
            } catch {
                DaemonCaptureExports.logger.debug("Export identity unavailable", ["error.type": .type(of: error)])
                return nil
            }
            #endif
        }
    }

    private let store: DaemonCaptureStore
    private let changes: ChangeSignal<Int>
    private var active: [URL: DaemonCaptureExportJob] = [:]

    init(store: DaemonCaptureStore, changes: ChangeSignal<Int> = .init()) {
        self.store = store
        self.changes = changes
    }

    func isExporting(_ captureID: String) -> Bool {
        active.values.contains { $0.captureID == captureID }
    }

    mutating func begin(_ capture: DaemonCaptureStatus, exportID: String?) throws -> DaemonCaptureExportJob {
        let captureID = capture.manifest.id
        let id = exportID ?? UUID().uuidString.lowercased()
        guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id.lowercased(),
              DaemonCaptureID.isValid(captureID) else {
            throw TrailError(code: .invalidArgument, message: "Invalid capture or export ID.")
        }
        var receipts = try read(captureID)
        guard !active.values.contains(where: { $0.captureID == captureID && UUID(uuidString: $0.exportID) == uuid }),
              !receipts.contains(where: { UUID(uuidString: $0.status.exportID) == uuid }) else {
            throw Self.duplicate
        }
        let package = capture.directory.resolvingSymlinksInPath()
        guard let source = Identity(at: package) else {
            throw TrailError(code: .invalidArgument, message: "The capture package is no longer available.")
        }
        let folder = try store.makeExportFolder(captureID, exportID: uuid)
        guard let reservation = Identity(at: folder) else {
            throw TrailError(code: .internal, message: "The export folder could not be confirmed.")
        }
        let job = DaemonCaptureExportJob(capture: capture, exportID: id, folder: folder, changes: changes)
        let status = DaemonCaptureExportStatus(exportID: id, phase: .rendering, startedAt: Date())
        receipts.insert(Receipt(
            package: package.path, source: source, kind: capture.manifest.kind,
            capturedAt: capture.manifest.createdAt, reservation: reservation, status: status
        ), at: 0)
        do {
            try save(receipts, for: captureID)
        } catch {
            // Without its receipt the reserved folder would refuse a retry with the same export ID.
            do {
                try FileManager.default.removeItem(at: folder)
            } catch let cleanup {
                Self.logger.debug(
                    "Unreceipted export folder kept", ["capture": .id(captureID), "error.type": .type(of: cleanup)]
                )
            }
            throw error
        }
        active[folder] = job
        changes.notifyAll()
        return job
    }

    mutating func finish(_ job: DaemonCaptureExportJob, result: DaemonCaptureExport?, interrupted: Bool = false) throws {
        guard active[job.folder] === job else {
            throw TrailError(code: .internal, message: "The export is no longer active.")
        }
        defer {
            active[job.folder] = nil
            changes.notifyAll()
        }
        var receipts = try read(job.captureID)
        guard let index = receipts.firstIndex(where: { $0.status.exportID == job.exportID }) else {
            throw TrailError(code: .internal, message: "The export receipt is missing.")
        }
        var receipt = receipts.remove(at: index)
        if let result {
            let package = job.source.resolvingSymlinksInPath()
            guard package.path == receipt.package, let source = receipt.source, Identity(at: package) == source,
                  result.kind == receipt.kind, result.exportID == job.exportID, result.captureID == job.captureID,
                  let output = Self.outputIdentity(result, in: job.folder, reservation: receipt.reservation) else {
                // The render ended: its receipt is terminal even when the file cannot be confirmed.
                receipt.status.phase = .failed
                receipts.insert(receipt, at: 0)
                try save(receipts, for: job.captureID)
                throw TrailError(code: .internal, message: "The exported file could not be confirmed.")
            }
            receipt.output = output
            receipt.status.phase = .completed
            receipt.status.result = result
            if result.kind == .video { receipt.status.progress = 100 }
        } else {
            receipt.status.phase = interrupted ? .interrupted : .failed
        }
        receipts.insert(receipt, at: 0)
        try save(receipts, for: job.captureID)
    }

    func includingExports(_ capture: DaemonCaptureStatus) -> DaemonCaptureStatus {
        var capture = capture
        capture.exports = nil
        let id = capture.manifest.id
        do {
            let receipts = try read(id)
            guard !receipts.isEmpty else { return capture }
            let package = capture.directory.resolvingSymlinksInPath()
            guard let source = Identity(at: package) else { return capture }
            let exports = receipts.filter {
                $0.package == package.path && $0.source == source &&
                $0.kind == capture.manifest.kind && $0.capturedAt == capture.manifest.createdAt
            }.map { current($0, captureID: id) }
            capture.exports = exports.isEmpty ? nil : exports
        } catch {
            Self.logger.debug("Export receipts unreadable", ["capture": .id(id), "error.type": .type(of: error)])
        }
        return capture
    }

    private func current(_ receipt: Receipt, captureID: String) -> DaemonCaptureExportStatus {
        var status = receipt.status
        let folder = directory(captureID).appendingPathComponent(status.exportID.lowercased(), isDirectory: true)
        if status.phase == .rendering {
            status.progress = active[folder]?.progress
        } else if status.phase == .completed {
            // A client can move its export out of the gallery after it receives the result.
            guard let result = status.result, result.captureID == captureID, result.exportID == status.exportID,
                  result.kind == receipt.kind, let output = receipt.output,
                  Self.outputIdentity(result, in: folder, reservation: receipt.reservation) == output
            else {
                status.phase = .unavailable
                status.progress = nil
                status.result = nil
                return status
            }
        }
        return status
    }

    private static func outputIdentity(
        _ result: DaemonCaptureExport, in folder: URL, reservation: Identity?
    ) -> Identity? {
        guard result.width > 0, result.height > 0, result.byteCount > 0,
              result.file.deletingLastPathComponent().path == folder.path,
              let reservation, Identity(at: folder) == reservation else { return nil }
        return Identity(at: result.file, byteCount: result.byteCount)
    }

    private func directory(_ id: String) -> URL {
        store.exportsDirectory.appendingPathComponent(id, isDirectory: true)
    }

    private func read(_ id: String) throws -> [Receipt] {
        guard DaemonCaptureID.isValid(id) else { return [] }
        let parent = directory(id)
        guard FileManager.default.fileExists(atPath: parent.path) else { return [] }
        guard Identity(at: parent) != nil else {
            throw TrailError(code: .internal, message: "The export directory could not be confirmed.")
        }
        let file = parent.appendingPathComponent("receipts.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw TrailError(code: .internal, message: "The export receipts are not a regular file.")
        }
        var receipts = try JSONDecoder().decode([Receipt].self, from: Data(contentsOf: file))
        receipts = receipts.filter { receipt in
            let status = receipt.status
            guard let uuid = UUID(uuidString: status.exportID),
                  uuid.uuidString.lowercased() == status.exportID.lowercased() else { return false }
            return (status.phase == .completed) == (status.result != nil)
        }
        for index in receipts.indices where receipts[index].status.phase == .rendering {
            let name = receipts[index].status.exportID.lowercased()
            if active[directory(id).appendingPathComponent(name, isDirectory: true)] == nil {
                receipts[index].status.phase = .interrupted
            }
        }
        return recent(receipts)
    }

    private func recent(_ receipts: [Receipt]) -> [Receipt] {
        var finished = 0
        return receipts.filter { receipt in
            if receipt.status.phase == .rendering { return true }
            finished += 1
            return finished <= Self.recentLimit
        }
    }

    private func save(_ receipts: [Receipt], for id: String) throws {
        let file = directory(id).appendingPathComponent("receipts.json")
        try JSONEncoder().encode(recent(receipts)).write(to: file, options: .atomic)
    }
}
