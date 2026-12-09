import Foundation
import Observation
import TrailLogging
import TrailClient

/// The selected app's crashes on one device, as the daemon keeps them, and the
/// one the pill over the device shows. New and changed crashes arrive on the daemon's `crashes`
/// flow, which the app state follows once for every device and hands to this device's workspace
/// (`receive`); a gap in it reloads the list (`reload`), and so does the first change after a failed
/// read. The list is never polled and has no reload button.
///
/// The list and the pill have one state each and never wait: a crash is known the moment it
/// happens. Only an open crash waits for its system report.
@MainActor
@Observable
final class CrashesController {
    enum ListState: Equatable {
        case requiresApplication
        case loading
        case loaded
        case failed(PresentationError)
    }

    enum DetailState: Equatable {
        case idle
        case loading
        case loaded
        case failed(PresentationError)
    }

    /// How long an open provisional crash waits for its system report per read.
    static let reportWait: Duration = .seconds(30)

    private(set) var listState: ListState = .requiresApplication
    /// The selected app's crashes, newest first.
    private(set) var crashes: [CrashSummary] = []
    /// The selected app's last live crash, until dismissed, revealed or relaunched.
    private(set) var alert: CrashSummary?
    /// The selected app's latest live crash while the app is down: the crash page offers to reopen
    /// it. Cleared when Trail relaunches the app or another app is selected.
    private(set) var applicationDownCrashID: String?
    /// Grows each time the pill asks the inspector to show a crash.
    private(set) var revealRequest: UInt64 = 0
    private(set) var revealedCrashID: String?

    private(set) var openCrashID: String?
    private(set) var detail: CrashReadResult?
    private(set) var detailState: DetailState = .idle
    /// An export or delete that failed, with the title that names it, until dismissed.
    private(set) var operationFailure: OperationFailure?

    struct OperationFailure {
        let title: LocalizedStringResource
        let error: PresentationError
    }

    private let deviceID: String
    private let service: any DesktopCrashesServicing
    private var applicationID: String?
    private var listTask: Task<Void, Never>?
    private var detailTask: Task<Void, Never>?
    private var revision: UInt64 = 0
    /// Crashes the pill already announced, so an update never brings a dismissed one back.
    private var announced: Set<String> = []
    /// Crashes received while the list request runs: its answer may predate them.
    private var receivedDuringLoad: [String: CrashSummary] = [:]

    init(deviceID: String, service: any DesktopCrashesServicing) {
        self.deviceID = deviceID
        self.service = service
    }

    /// Sections by the app version the report wrote, newest crash's version first; crashes
    /// without one go last, together.
    var sections: [(version: String?, crashes: [CrashSummary])] {
        var order: [String?] = []
        var byVersion: [String?: [CrashSummary]] = [:]
        for crash in crashes {
            let version = Self.version(of: crash)
            if byVersion[version] == nil { order.append(version) }
            byVersion[version, default: []].append(crash)
        }
        let withVersion = order.filter { $0 != nil }
        let ordered: [String?] = withVersion + (byVersion[nil] == nil ? [] : [nil])
        return ordered.map { ($0, byVersion[$0] ?? []) }
    }

    /// `5.42.0 (1203)`, `5.42.0` or `(1203)`, as the report wrote them.
    static func version(of crash: CrashSummary) -> String? {
        switch (crash.application?.version, crash.application?.build) {
        case let (version?, build?): "\(version) (\(build))"
        case let (version?, nil): version
        case let (nil, build?): "(\(build))"
        case (nil, nil): nil
        }
    }

    func setTarget(applicationID: String?) {
        guard applicationID != self.applicationID else { return }
        self.applicationID = applicationID
        if let applicationID, alert?.applicationID != applicationID { alert = nil }
        applicationDownCrashID = applicationID == nil ? nil : alert?.id
        closeCrash()
        reload()
    }

    /// One read of the collection: the topic carries changes, not the list, so the list is read when
    /// the app is chosen and after a gap (changes the topic lost).
    func reload() {
        listTask?.cancel()
        revision &+= 1
        guard let applicationID else {
            crashes = []
            listState = .requiresApplication
            return
        }
        let revision = revision
        receivedDuringLoad = [:]
        listState = .loading
        listTask = Task { [weak self, service, deviceID] in
            do {
                let crashes = try await service.crashes(deviceID: deviceID, applicationID: applicationID)
                guard let self, self.revision == revision else { return }
                var merged = crashes
                for crash in self.receivedDuringLoad.values {
                    if let index = merged.firstIndex(where: { $0.id == crash.id }) {
                        merged[index] = crash
                    } else {
                        merged.append(crash)
                    }
                }
                self.receivedDuringLoad = [:]
                self.crashes = merged.sorted { $0.occurredAt > $1.occurredAt }
                self.listState = .loaded
            } catch {
                guard let self, self.revision == revision, !Task.isCancelled else { return }
                let failure = PresentationError.map(error)
                DesktopLog.runtime.debug("Crash list failed code=\(error: error)")
                self.listState = .failed(failure)
            }
        }
    }

    /// A crash created or changed on this device.
    func receive(_ change: CrashChange) {
        let crash = change.crash
        guard crash.deviceID == deviceID else { return }
        // A failed read is retried by the next thing the daemon tells us, not by a button.
        if case .failed = listState, applicationID != nil { reload() }
        if let applicationID, crash.applicationID == applicationID {
            if listState == .loading { receivedDuringLoad[crash.id] = crash }
            if let index = crashes.firstIndex(where: { $0.id == crash.id }) {
                crashes[index] = crash
            } else {
                crashes.insert(crash, at: 0)
                crashes.sort { $0.occurredAt > $1.occurredAt }
            }
        }
        if applicationID == nil || crash.applicationID == applicationID {
            if crash.discovery == .live, crash.processRole == .application,
               announced.insert(crash.id).inserted {
                alert = crash
                applicationDownCrashID = applicationID == nil ? nil : crash.id
            } else if alert?.id == crash.id {
                alert = crash
            }
        }
        if crash.id == openCrashID, change.kind == .updated { load(crash.id, wait: nil) }
    }

    func dismissAlert() {
        alert = nil
    }

    /// The pill's "View": the inspector shows this crash.
    func reveal(_ crashID: String) {
        alert = nil
        revealedCrashID = crashID
        revealRequest &+= 1
    }

    func consumeReveal() -> String? {
        defer { revealedCrashID = nil }
        return revealedCrashID
    }

    func openCrash(_ crashID: String) {
        guard crashID != openCrashID else { return }
        openCrashID = crashID
        detail = nil
        load(crashID, wait: nil)
    }

    func closeCrash() {
        detailTask?.cancel()
        detailTask = nil
        openCrashID = nil
        detail = nil
        detailState = .idle
    }

    /// The selected app runs again (relaunched from the crash page): its crash is no longer news.
    func applicationRelaunched() {
        alert = nil
        applicationDownCrashID = nil
    }

    private func load(_ crashID: String, wait: Duration?) {
        detailTask?.cancel()
        if detail == nil { detailState = .loading }
        detailTask = Task { [weak self, service] in
            do {
                let result = try await service.crash(crashID, wait: wait)
                guard let self, self.openCrashID == crashID, !Task.isCancelled else { return }
                self.detail = result
                self.detailState = .loaded
                // Still waiting for the system report: wait for it once, in the open page only.
                if wait == nil, result.summary.completeness == .provisional,
                   result.summary.pendingReason == .awaitingSystemReport
                {
                    self.load(crashID, wait: Self.reportWait)
                }
            } catch {
                guard let self, self.openCrashID == crashID, !Task.isCancelled else { return }
                let failure = PresentationError.map(error)
                DesktopLog.runtime.debug("Crash read failed code=\(error: error)")
                if self.detail == nil { self.detailState = .failed(failure) }
            }
        }
    }

    /// Writes the crash and its raw sources into a new folder inside `directory`; returns the folder.
    func export(_ crashIDs: [String], to directory: URL) async -> URL? {
        var last: URL?
        do {
            for crashID in crashIDs {
                last = URL(fileURLWithPath: try await service.exportCrash(crashID, directory: directory.path).path)
            }
            return crashIDs.count == 1 ? last : directory
        } catch {
            let failure = PresentationError.map(error)
            DesktopLog.runtime.debug("Crash export failed code=\(error: error)")
            operationFailure = OperationFailure(title: "crash.export_failed", error: failure)
            return nil
        }
    }

    /// Deletes these crashes (a version's section of the list).
    func delete(_ crashIDs: [String]) async {
        guard !crashIDs.isEmpty else { return }
        do {
            let deleted = Set(try await service.deleteCrashes(crashIDs))
            if let alertID = alert?.id, deleted.contains(alertID) { alert = nil }
            if let downID = applicationDownCrashID, deleted.contains(downID) { applicationDownCrashID = nil }
            if let openID = openCrashID, deleted.contains(openID) { closeCrash() }
            // The receipt names what is gone; no second read.
            crashes.removeAll { deleted.contains($0.id) }
        } catch {
            let failure = PresentationError.map(error)
            DesktopLog.runtime.debug("Crash delete failed code=\(error: error)")
            operationFailure = OperationFailure(title: "crashes.delete_failed", error: failure)
        }
    }

    func dismissOperationError() {
        operationFailure = nil
    }

    func stop() {
        listTask?.cancel()
        detailTask?.cancel()
        listTask = nil
        detailTask = nil
    }
}
