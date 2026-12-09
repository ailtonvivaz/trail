import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop crashes controller")
struct CrashesControllerTests {
    static func crash(
        id: String,
        app: String = "app.one",
        version: String? = "1.0",
        completeness: CrashCompleteness = .provisional,
        at offset: TimeInterval = 0
    ) -> CrashSummary {
        CrashSummary(
            id: id,
            deviceID: "ios:one",
            applicationID: app,
            processName: "One",
            processID: 42,
            processRole: .application,
            discovery: .live,
            kind: .swiftFatal,
            completeness: completeness,
            pendingReason: completeness == .provisional ? .awaitingSystemReport : nil,
            occurredAt: Date(timeIntervalSince1970: 1_800_000_000 + offset),
            exception: nil,
            message: "Fatal error: boom",
            application: version.map { CrashApplicationInfo(version: $0, build: "7") },
            frames: []
        )
    }

    @MainActor
    @Test("No app selected reads nothing; selecting one lists its crashes in version sections")
    func listsBySection() async {
        let service = CrashesServiceFake(crashes: [
            Self.crash(id: "B", version: "2.0", at: 10),
            Self.crash(id: "A", version: "1.0", at: 0),
            Self.crash(id: "C", version: nil, at: -10),
        ])
        let controller = CrashesController(deviceID: "ios:one", service: service)
        controller.setTarget(applicationID: nil)
        #expect(controller.listState == .requiresApplication)
        #expect(service.listCalls == 0)

        controller.setTarget(applicationID: "app.one")
        #expect(await poll { controller.listState == .loaded })
        #expect(controller.sections.map(\.version) == ["2.0 (7)", "1.0 (7)", nil])
    }

    @MainActor
    @Test("A failed list read is retried by the next change on the topic, with no button")
    func failedListRecoversOnTheNextChange() async {
        let service = CrashesServiceFake(crashes: [Self.crash(id: "A")])
        service.failNextList()
        let controller = CrashesController(deviceID: "ios:one", service: service)
        controller.setTarget(applicationID: "app.one")
        #expect(await poll { if case .failed = controller.listState { true } else { false } })

        controller.receive(CrashChange(kind: .created, crash: Self.crash(id: "B", at: 5)))

        #expect(await poll { controller.listState == .loaded })
        #expect(Set(controller.crashes.map(\.id)) == ["A", "B"])
    }

    @MainActor
    @Test("A live crash of the selected app shows the pill and joins the list; another app's does neither")
    func receiveScopesToTheApp() async {
        let controller = CrashesController(deviceID: "ios:one", service: CrashesServiceFake(crashes: []))
        controller.setTarget(applicationID: "app.one")
        #expect(await poll { controller.listState == .loaded })

        controller.receive(CrashChange(kind: .created, crash: Self.crash(id: "X", app: "app.other")))
        #expect(controller.alert == nil)
        #expect(controller.crashes.isEmpty)

        controller.receive(CrashChange(kind: .created, crash: Self.crash(id: "Y")))
        #expect(controller.alert?.id == "Y")
        #expect(controller.applicationDownCrashID == "Y")
        #expect(controller.crashes.map(\.id) == ["Y"])

        controller.receive(CrashChange(kind: .updated, crash: Self.crash(id: "Y", completeness: .complete)))
        #expect(controller.crashes.first?.completeness == .complete)
        #expect(controller.alert?.completeness == .complete)

        // A crash first unnamed, named by a later update, still gets its pill once.
        controller.dismissAlert()
        controller.receive(CrashChange(kind: .updated, crash: Self.crash(id: "Z", at: 5)))
        #expect(controller.alert?.id == "Z")
        controller.dismissAlert()
        controller.receive(CrashChange(kind: .updated, crash: Self.crash(id: "Z", completeness: .complete, at: 5)))
        #expect(controller.alert == nil)

        controller.reveal("Y")
        #expect(controller.alert == nil)
        #expect(controller.revealRequest == 1)
        #expect(controller.consumeReveal() == "Y")
        #expect(controller.applicationDownCrashID == "Z")
        controller.applicationRelaunched()
        #expect(controller.applicationDownCrashID == nil)
    }

    @MainActor
    @Test("A crash that arrives while the list loads stays in the list the older answer brings")
    func crashDuringLoadSurvives() async {
        let service = CrashesServiceFake(crashes: [Self.crash(id: "OLD", at: -10)])
        let controller = CrashesController(deviceID: "ios:one", service: service)
        controller.setTarget(applicationID: "app.one")
        #expect(controller.listState == .loading)
        controller.receive(CrashChange(kind: .created, crash: Self.crash(id: "NEW")))
        #expect(await poll { controller.listState == .loaded })
        #expect(controller.crashes.map(\.id) == ["NEW", "OLD"])
    }

    @MainActor
    @Test("An open provisional crash waits for its system report; the list never does")
    func openWaitsOnlyInDetail() async {
        let service = CrashesServiceFake(crashes: [Self.crash(id: "P")])
        let controller = CrashesController(deviceID: "ios:one", service: service)
        controller.setTarget(applicationID: "app.one")
        #expect(await poll { controller.listState == .loaded })
        #expect(service.waits.isEmpty)

        controller.openCrash("P")
        #expect(await poll { service.waits.count == 2 })
        #expect(service.waits == [nil, CrashesController.reportWait])
    }

    @MainActor
    @Test("Deleting a version's section removes only those crashes and closes the open one among them")
    func deleteVersionSection() async {
        let service = CrashesServiceFake(crashes: [
            Self.crash(id: "B", version: "2.0", at: 10),
            Self.crash(id: "A", version: "1.0", at: 0),
            Self.crash(id: "A2", version: "1.0", at: -5),
        ])
        let controller = CrashesController(deviceID: "ios:one", service: service)
        controller.setTarget(applicationID: "app.one")
        #expect(await poll { controller.listState == .loaded })
        controller.openCrash("A")

        let section = controller.sections.first { $0.version == "1.0 (7)" }
        await controller.delete(section?.crashes.map(\.id) ?? [])
        #expect(service.deleted == ["A", "A2"])
        #expect(controller.openCrashID == nil)
        #expect(await poll { controller.crashes.map(\.id) == ["B"] })
    }
}

final class CrashesServiceFake: DesktopCrashesServicing, @unchecked Sendable {
    private let state: Mutex<(crashes: [CrashSummary], listCalls: Int, waits: [Duration?])>

    init(crashes: [CrashSummary]) {
        state = Mutex((crashes, 0, []))
    }

    var listCalls: Int { state.withLock { $0.listCalls } }
    var waits: [Duration?] { state.withLock { $0.waits } }
    var deleted: [String] { deletedIDs.withLock { $0 } }
    private let deletedIDs = Mutex<[String]>([])

    func deleteCrashes(_ crashIDs: [String]) async throws -> [String] {
        deletedIDs.withLock { $0 += crashIDs }
        state.withLock { value in value.crashes.removeAll { crashIDs.contains($0.id) } }
        return crashIDs
    }

    private let failures = Mutex(0)

    func failNextList() { failures.withLock { $0 += 1 } }

    func crashes(deviceID: String, applicationID: String) async throws -> [CrashSummary] {
        if failures.withLock({ value in
            defer { value = max(0, value - 1) }
            return value > 0
        }) {
            throw TrailClientError(code: .invalidArgument, message: "Unavailable.")
        }
        return state.withLock { value in
            value.listCalls += 1
            return value.crashes.filter { $0.applicationID == applicationID }
        }
    }

    func crash(_ crashID: String, wait: Duration?) async throws -> CrashReadResult {
        let summary = state.withLock { value -> CrashSummary? in
            value.waits.append(wait)
            return value.crashes.first { $0.id == crashID }
        }
        guard let summary else { throw TrailClientError(code: .invalidArgument, message: "No crash.") }
        return CrashReadResult(
            summary: summary,
            report: nil,
            path: "/tmp/crashes/\(crashID)",
            metadata: .init(protocolVersion: .current, correlationID: "crash")
        )
    }
}

@MainActor
private func poll(_ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<200 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@Suite("Desktop crash stack")
struct CrashStackItemTests {
    static func frame(_ index: Int, _ image: String) -> CrashFrame {
        CrashFrame(index: index, image: image, symbol: "f\(index)")
    }

    @Test("Runs of system frames fold into one item in report order; a lone one shows as itself")
    func foldsSystemRuns() {
        let frames = [
            Self.frame(0, "libsystem_kernel.dylib"), Self.frame(1, "libc.dylib"),
            Self.frame(2, "App.debug.dylib"),
            Self.frame(3, "UIKitCore"),
            Self.frame(4, "App.debug.dylib"),
            Self.frame(5, "dyld_sim"), Self.frame(6, "dyld"),
        ]
        let items = CrashStackItem.items(frames) { $0.image == "App.debug.dylib" }
        let shape: [String] = items.map { item in
            switch item {
            case let .frame(frame, isApplication): "\(isApplication ? "app" : "sys")\(frame.index)"
            case let .system(run): "fold\(run.map(\.index))"
            }
        }
        #expect(shape == ["fold[0, 1]", "app2", "sys3", "app4", "fold[5, 6]"])
        #expect(Set(items.map(\.id)).count == items.count)
    }

    @Test("A stack with no app frame shows every frame")
    func noAppFrames() {
        let items = CrashStackItem.items([Self.frame(0, "libc.dylib"), Self.frame(1, "dyld")]) { _ in false }
        #expect(items.count == 2)
    }
}
